"""Deterministic, data-only checkpoint packaging for native restoration models."""
import hashlib
import json
import torch


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def export(state_dict, destination, source, digest, revision):
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_suffix(".tmp")
    tensors = {}
    for name, value in sorted(state_dict.items()):
        if not isinstance(name, str) or not isinstance(value, torch.Tensor):
            raise RuntimeError(f"Unexpected entry in state_dict: {name!r}")
        if value.layout != torch.strided:
            raise RuntimeError(f"Unsupported sparse tensor: {name}")
        tensors[name] = value.detach().to("cpu", dtype=torch.float32).contiguous()

    header_values = {}
    payload = bytearray()
    for name, tensor in tensors.items():
        shape = list(tensor.shape)
        data = tensor.numpy().tobytes(order="C")
        start = len(payload)
        payload.extend(data)
        header_values[name] = {
            "dtype": "F32",
            "shape": shape,
            "data_offsets": [start, len(payload)],
        }
    header_values["__metadata__"] = {
        "source_sha256": digest,
        "source_snapshot": revision,
        "format_version": "1",
    }
    header = json.dumps(
        header_values, sort_keys=True, separators=(",", ":")
    ).encode("utf-8")
    header += b" " * (-len(header) % 8)
    with temporary.open("wb") as handle:
        handle.write(len(header).to_bytes(8, "little"))
        handle.write(header)
        handle.write(payload)
    archive_digest = sha256(temporary)
    temporary.replace(destination)

    manifest = {
        "format_version": 1,
        "source": source,
        "source_snapshot": revision,
        "source_sha256": digest,
        "archive_sha256": archive_digest,
        "tensor_count": len(tensors),
        "tensors": header_values,
    }
    manifest_path = destination.with_name(destination.stem + "-manifest.json")
    manifest_path.write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n"
    )
    if sha256(destination) != archive_digest:
        raise RuntimeError("Exported archive digest mismatch")
    print(json.dumps({
        "archive": str(destination),
        "archive_sha256": archive_digest,
        "tensor_count": len(tensors),
        "payload_bytes": len(payload),
    }, indent=2))
