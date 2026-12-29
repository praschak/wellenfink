import MLX

struct MLXRuntime {
    func probe() -> Float {
        let input = MLXArray([1, 2, 3] as [Float])
        let result = (input + 1).sum()
        result.eval()
        return result.item(Float.self)
    }
}
