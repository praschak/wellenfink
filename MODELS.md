# Wellenfink model data v1

The release assets are Float32 SafeTensors archives converted for the native Swift/MLX engines. They contain tensor data and metadata. Both retain their upstream licenses. No endorsement by the original authors is implied.

| Archive | Authors and source | License | Bytes |
| --- | --- | --- | ---: |
| [apollo.safetensors](https://github.com/praschak/wellenfink/releases/download/models-v1/apollo.safetensors) | Kai Li and Yi Luo, [Apollo checkpoint](https://huggingface.co/JusperLee/Apollo/tree/c68bd80fdd9c0d93d2f4a833cb154624f660a561) | [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) | 66,368,656 |
| [mpascnet.safetensors](https://github.com/praschak/wellenfink/releases/download/models-v1/mpascnet.safetensors) | Xinlong Deng, Yu Xia, Qiuqiang Kong, Yin Cao and Jie Jiang, [MPASCNet checkpoint](https://huggingface.co/Xinghour/MPASCNet/tree/2703c2709dcb90bc24c35bfa272b6e6f6a7f3177) | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | 25,963,992 |

The [SHA-256 list](SHA256SUMS) covers the converted files. Conversion extracts model parameters from the original checkpoints, re-encodes them as data-only tensors and records the source digest. The manifests in macOS/Restoration record the exact snapshot, both hashes, tensor shapes and offsets.

- [Apollo](https://github.com/JusperLee/Apollo), based on *Apollo: Band-sequence Modeling for High-Quality Music Restoration in Compressed Audio*, ICASSP 2025. See [NOTICE](NOTICE) and [CC BY-SA terms](LICENSE).
- [MPASCNet](https://github.com/Xinghour/MPASCNet/tree/93a6bbf527d91710a65b49c01679d08af7bea387), © 2026 MPASCNet Authors. The implementation uses [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0). The weights have their own license as shown above.
