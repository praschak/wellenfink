#include <Accelerate/Accelerate.h>

#include <algorithm>
#include <cmath>
#include <complex>
#include <cstddef>
#include <numbers>
#include <stdexcept>
#include <vector>

namespace {

using Complex = std::complex<double>;

class Bluestein {
public:
    explicit Bluestein(int length) : length_(length) {
        size_t capacity = 1;
        while (capacity < static_cast<size_t>(2 * length - 1)) {
            capacity <<= 1;
        }
        capacity_ = capacity;
        logCapacity_ = static_cast<vDSP_Length>(std::log2(static_cast<double>(capacity)));
        setup_ = vDSP_create_fftsetupD(logCapacity_, kFFTRadix2);
        if (!setup_) {
            throw std::runtime_error("Unable to create vDSP FFT setup");
        }
        forwardChirp_ = makeChirp(false);
        inverseChirp_ = makeChirp(true);
        forwardChirpFFT_ = fft(forwardChirp_, false);
        inverseChirpFFT_ = fft(inverseChirp_, false);
    }

    ~Bluestein() {
        if (setup_) {
            vDSP_destroy_fftsetupD(setup_);
        }
    }

    std::vector<Complex> forward(const std::vector<Complex>& input) {
        return transform(input, false);
    }

    std::vector<Complex> inverse(const std::vector<Complex>& input) {
        return transform(input, true);
    }

private:
    int length_;
    size_t capacity_;
    vDSP_Length logCapacity_;
    FFTSetupD setup_ = nullptr;
    std::vector<Complex> forwardChirp_;
    std::vector<Complex> inverseChirp_;
    std::vector<Complex> forwardChirpFFT_;
    std::vector<Complex> inverseChirpFFT_;

    std::vector<Complex> makeChirp(bool inverse) const {
        std::vector<Complex> result(capacity_, Complex(0, 0));
        const double sign = inverse ? 1.0 : -1.0;
        for (int index = -length_ + 1; index < length_; ++index) {
            const double angle = sign * std::numbers::pi_v<double> * index * index / length_;
            const int paddedIndex = (index + static_cast<int>(capacity_)) % static_cast<int>(capacity_);
            result[paddedIndex] = Complex(std::cos(angle), std::sin(angle));
        }
        return result;
    }

    std::vector<Complex> fft(const std::vector<Complex>& input, bool inverse) const {
        if (input.size() != capacity_) {
            throw std::invalid_argument("Incorrect FFT capacity");
        }
        std::vector<double> real(capacity_);
        std::vector<double> imaginary(capacity_);
        for (size_t index = 0; index < capacity_; ++index) {
            real[index] = input[index].real();
            imaginary[index] = input[index].imag();
        }
        DSPDoubleSplitComplex split{real.data(), imaginary.data()};
        vDSP_fft_zipD(
            setup_, &split, 1, logCapacity_,
            inverse ? kFFTDirection_Inverse : kFFTDirection_Forward
        );
        std::vector<Complex> output(capacity_);
        for (size_t index = 0; index < capacity_; ++index) {
            output[index] = Complex(real[index], imaginary[index]);
        }
        return output;
    }

    std::vector<Complex> transform(const std::vector<Complex>& input, bool inverse) const {
        if (static_cast<int>(input.size()) != length_) {
            throw std::invalid_argument("Incorrect arbitrary FFT length");
        }
        const auto& chirp = inverse ? inverseChirp_ : forwardChirp_;
        const auto& chirpFFT = inverse ? forwardChirpFFT_ : inverseChirpFFT_;
        std::vector<Complex> weighted(capacity_, Complex(0, 0));
        for (int index = 0; index < length_; ++index) {
            weighted[index] = input[index] * chirp[index];
        }
        auto transformed = fft(weighted, false);
        for (size_t index = 0; index < capacity_; ++index) {
            transformed[index] *= chirpFFT[index];
        }
        transformed = fft(transformed, true);
        std::vector<Complex> output(length_);
        for (int index = 0; index < length_; ++index) {
            output[index] = transformed[index] * chirp[index] / static_cast<double>(capacity_);
            if (inverse) {
                output[index] /= static_cast<double>(length_);
            }
        }
        return output;
    }
};

int reflectedIndex(int index, int count) {
    if (count <= 1) {
        return 0;
    }
    const int period = 2 * (count - 1);
    int reflected = index % period;
    if (reflected < 0) {
        reflected += period;
    }
    if (reflected >= count) {
        reflected = period - reflected;
    }
    return reflected;
}

class SpectralPlan {
public:
    SpectralPlan() : transform_(882) {
        hann_.resize(882);
        for (int index = 0; index < 882; ++index) {
            hann_[index] = 0.5 * (1.0 - std::cos(2.0 * std::numbers::pi_v<double> * index / 882));
        }
    }

    void analyze(const float *input, int frameCount, float *real, float *imaginary) {
        std::vector<double> padded(frameCount + 882);
        for (int index = 0; index < frameCount + 882; ++index) {
            padded[index] = input[reflectedIndex(index - 441, frameCount)];
        }
        const int timeFrames = frameCount / 441 + 1;
        std::vector<Complex> spectrumInput(882);
        for (int frame = 0; frame < timeFrames; ++frame) {
            const int start = frame * 441;
            for (int index = 0; index < 882; ++index) {
                spectrumInput[index] = Complex(padded[start + index] * hann_[index], 0.0);
            }
            const auto spectrum = transform_.forward(spectrumInput);
            for (int bin = 0; bin < 442; ++bin) {
                real[frame * 442 + bin] = static_cast<float>(spectrum[bin].real());
                imaginary[frame * 442 + bin] = static_cast<float>(spectrum[bin].imag());
            }
        }
    }

    void synthesize(const float *real, const float *imaginary, int frameCount, float *output) {
        std::vector<double> reconstructed(frameCount + 882, 0.0);
        std::vector<double> normalization(frameCount + 882, 0.0);
        const int timeFrames = frameCount / 441 + 1;
        for (int frame = 0; frame < timeFrames; ++frame) {
            const int start = frame * 441;
            std::vector<Complex> spectrum(882);
            for (int bin = 0; bin < 442; ++bin) {
                spectrum[bin] = Complex(real[frame * 442 + bin], imaginary[frame * 442 + bin]);
            }
            for (int bin = 442; bin < 882; ++bin) {
                spectrum[bin] = std::conj(spectrum[882 - bin]);
            }
            const auto timeDomain = transform_.inverse(spectrum);
            for (int index = 0; index < 882; ++index) {
                reconstructed[start + index] += timeDomain[index].real() * hann_[index];
                normalization[start + index] += hann_[index] * hann_[index];
            }
        }
        for (int index = 0; index < frameCount; ++index) {
            const double value = normalization[index + 441] > 1e-12
                ? reconstructed[index + 441] / normalization[index + 441]
                : 0.0;
            output[index] = static_cast<float>(value);
        }
    }

private:
    Bluestein transform_;
    std::vector<double> hann_;
};

} // namespace

extern "C" void *apollo_stft_create() {
    try {
        return new SpectralPlan();
    } catch (...) {
        return nullptr;
    }
}

extern "C" void apollo_stft_destroy(void *plan) {
    delete static_cast<SpectralPlan *>(plan);
}

extern "C" int apollo_stft_analyze(
    void *plan, const float *input, int channels, int frame_count,
    float *real, float *imaginary
) {
    if (!plan || !input || !real || !imaginary || channels <= 0 || frame_count <= 0) {
        return -1;
    }
    try {
        const int spectrumSize = (frame_count / 441 + 1) * 442;
        for (int channel = 0; channel < channels; ++channel) {
            static_cast<SpectralPlan *>(plan)->analyze(
                input + channel * frame_count, frame_count,
                real + channel * spectrumSize, imaginary + channel * spectrumSize
            );
        }
        return 0;
    } catch (...) {
        return -2;
    }
}

extern "C" int apollo_stft_synthesize(
    void *plan, const float *real, const float *imaginary,
    int channels, int frame_count, float *output
) {
    if (!plan || !real || !imaginary || !output || channels <= 0 || frame_count <= 0) {
        return -1;
    }
    try {
        const int spectrumSize = (frame_count / 441 + 1) * 442;
        for (int channel = 0; channel < channels; ++channel) {
            static_cast<SpectralPlan *>(plan)->synthesize(
                real + channel * spectrumSize, imaginary + channel * spectrumSize,
                frame_count, output + channel * frame_count
            );
        }
        return 0;
    } catch (...) {
        return -2;
    }
}

extern "C" int apollo_stft_roundtrip(const float *input, int frame_count, float *output, float *max_absolute_error) {
    if (!input || !output || !max_absolute_error || frame_count <= 0) {
        return -1;
    }
    try {
        constexpr int transformLength = 882;
        constexpr int bins = 442;
        constexpr int hop = 441;
        constexpr int padding = transformLength / 2;
        Bluestein transform(transformLength);
        std::vector<double> hann(transformLength);
        for (int index = 0; index < transformLength; ++index) {
            hann[index] = 0.5 * (1.0 - std::cos(2.0 * std::numbers::pi_v<double> * index / transformLength));
        }

        std::vector<double> padded(frame_count + transformLength);
        for (int index = 0; index < frame_count + transformLength; ++index) {
            padded[index] = input[reflectedIndex(index - padding, frame_count)];
        }
        std::vector<double> reconstructed(padded.size(), 0.0);
        std::vector<double> normalization(padded.size(), 0.0);
        const int frameCount = frame_count / hop + 1;

        for (int frame = 0; frame < frameCount; ++frame) {
            const int start = frame * hop;
            std::vector<Complex> spectrumInput(transformLength);
            for (int index = 0; index < transformLength; ++index) {
                spectrumInput[index] = Complex(padded[start + index] * hann[index], 0.0);
            }
            auto spectrum = transform.forward(spectrumInput);
            for (int index = bins; index < transformLength; ++index) {
                spectrum[index] = std::conj(spectrum[transformLength - index]);
            }
            auto timeDomain = transform.inverse(spectrum);
            for (int index = 0; index < transformLength; ++index) {
                reconstructed[start + index] += timeDomain[index].real() * hann[index];
                normalization[start + index] += hann[index] * hann[index];
            }
        }

        *max_absolute_error = 0.0f;
        for (int index = 0; index < frame_count; ++index) {
            const double value = normalization[index + padding] > 1e-12
                ? reconstructed[index + padding] / normalization[index + padding]
                : 0.0;
            output[index] = static_cast<float>(value);
            *max_absolute_error = std::max(
                *max_absolute_error,
                static_cast<float>(std::abs(value - input[index]))
            );
        }
        return 0;
    } catch (...) {
        return -2;
    }
}
