#include <cmath>
#include <cstdio>
#include <vector>

#include "../App/ApolloLiveRadio-Bridging-Header.h"

int main() {
    constexpr int count = 282240;
    std::vector<float> input(count);
    std::vector<float> output(count);
    for (int index = 0; index < count; ++index) {
        input[index] = static_cast<float>(
            0.4 * std::sin(index * 0.017) + 0.2 * std::cos(index * 0.071)
        );
    }
    float error = 0;
    const int status = apollo_stft_roundtrip(input.data(), count, output.data(), &error);
    std::printf("status=%d max_absolute_error=%.9g\n", status, error);
    return status == 0 && error <= 0.0001 ? 0 : 1;
}
