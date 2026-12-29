#include "../Audio/ArbitraryFFT.cpp"

#include <cstdio>

int main() {
    Bluestein transform(3);
    std::vector<Complex> input{{1, 0}, {2, 0}, {3, 0}};
    auto forward = transform.forward(input);
    for (const auto& value : forward) {
        std::printf("%.9f %+.9fi\n", value.real(), value.imag());
    }
    auto inverse = transform.inverse(forward);
    std::printf("inverse\n");
    for (const auto& value : inverse) {
        std::printf("%.9f %+.9fi\n", value.real(), value.imag());
    }
    return 0;
}
