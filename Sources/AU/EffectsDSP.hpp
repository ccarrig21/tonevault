#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>
#include <atomic>
#include <mutex>

namespace tv {

constexpr float kPi = 3.14159265358979323846f;

inline float dbToLin(float d) { return std::pow(10.0f, d / 20.0f); }
inline float linToDb(float x) { return 20.0f * std::log10(std::max(x, 1e-6f)); }
inline float fastTanh(float x) {
    if (x < -3.0f) return -1.0f;
    if (x > 3.0f) return 1.0f;
    float x2 = x * x;
    return x * (27.0f + x2) / (27.0f + 9.0f * x2);
}

// RBJ Cookbook Biquad
// type: 0 low shelf, 1 peaking, 2 high shelf, 3 low-pass, 4 high-pass
struct Biquad {
    float b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0, z1 = 0, z2 = 0;

    inline float run(float x) {
        float y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }

    void reset() { z1 = z2 = 0; }

    void set(int type, double fs, double f0, double dB, double Q) {
        f0 = std::clamp(f0, 10.0, fs * 0.48);
        Q = std::max(0.1, Q);
        double A = std::pow(10.0, dB / 40.0);
        double w = 2.0 * M_PI * f0 / fs;
        double c = std::cos(w), s = std::sin(w);
        double al = (type == 0 || type == 2) ? (s * 0.5 * std::sqrt(2.0)) : (s / (2.0 * Q));
        double sA = 2.0 * std::sqrt(A) * al;
        double B0 = 1, B1 = 0, B2 = 0, A0 = 1, A1 = 0, A2 = 0;

        if (type == 0) { // Low shelf
            B0 = A * ((A + 1) - (A - 1) * c + sA);
            B1 = 2 * A * ((A - 1) - (A + 1) * c);
            B2 = A * ((A + 1) - (A - 1) * c - sA);
            A0 = (A + 1) + (A - 1) * c + sA;
            A1 = -2 * ((A - 1) + (A + 1) * c);
            A2 = (A + 1) + (A - 1) * c - sA;
        } else if (type == 2) { // High shelf
            B0 = A * ((A + 1) + (A - 1) * c + sA);
            B1 = -2 * A * ((A - 1) + (A + 1) * c);
            B2 = A * ((A + 1) + (A - 1) * c - sA);
            A0 = (A + 1) - (A - 1) * c + sA;
            A1 = 2 * ((A - 1) - (A + 1) * c);
            A2 = (A + 1) - (A - 1) * c - sA;
        } else if (type == 1) { // Peaking
            B0 = 1 + al * A; B1 = -2 * c; B2 = 1 - al * A;
            A0 = 1 + al / A; A1 = -2 * c; A2 = 1 - al / A;
        } else if (type == 3) { // Low-pass
            B0 = (1 - c) * 0.5; B1 = 1 - c; B2 = (1 - c) * 0.5;
            A0 = 1 + al; A1 = -2 * c; A2 = 1 - al;
        } else if (type == 4) { // High-pass
            B0 = (1 + c) * 0.5; B1 = -(1 + c); B2 = (1 + c) * 0.5;
            A0 = 1 + al; A1 = -2 * c; A2 = 1 - al;
        }
        b0 = (float)(B0 / A0); b1 = (float)(B1 / A0); b2 = (float)(B2 / A0);
        a1 = (float)(A1 / A0); a2 = (float)(A2 / A0);
    }
};

// ============================================================================
// Zero-Latency Hybrid Partitioned FFT IR Convolver
// 128-tap direct FIR head + 256-point Overlap-Save FFT tail (up to 8320 samples)
// ============================================================================
class IRConvolver {
public:
    static constexpr int B = 128;
    static constexpr int N = 256;
    static constexpr int MAX_PARTS = 64; // 64 * 128 + 128 = 8320 samples (~173ms @ 48kHz)

    IRConvolver() { initFFT(); }

    void load(const float *ir, int count) {
        std::fill(head.begin(), head.end(), 0.0f);
        numParts = 0;
        if (!ir || count <= 0) return;

        const int maxLen = B + MAX_PARTS * B;
        const int len = std::min(count, maxLen);

        // Energy normalization so swapping IR packs stays near unity gain
        double energy = 0.0;
        for (int i = 0; i < len; ++i) energy += (double)ir[i] * (double)ir[i];
        float scale = (energy > 1e-8) ? (float)(1.0 / std::sqrt(energy)) : 1.0f;
        scale = std::clamp(scale, 0.05f, 10.0f);

        std::vector<float> buf(len, 0.0f);
        for (int i = 0; i < len; ++i) buf[i] = ir[i] * scale;
        // Short fade-out if truncated
        if (count > maxLen) {
            for (int i = 0; i < 64; ++i) {
                buf[len - 64 + i] *= (1.0f - (float)i / 64.0f);
            }
        }

        const int headLen = std::min(len, B);
        for (int i = 0; i < headLen; ++i) head[i] = buf[i];

        const int tailLen = std::max(0, len - B);
        numParts = (tailLen + B - 1) / B;
        partRe.assign(numParts, std::array<float, N>{});
        partIm.assign(numParts, std::array<float, N>{});
        fdlRe.assign(std::max(1, numParts), std::array<float, N>{});
        fdlIm.assign(std::max(1, numParts), std::array<float, N>{});

        for (int p = 0; p < numParts; ++p) {
            auto &re = partRe[p];
            auto &im = partIm[p];
            re.fill(0.0f);
            im.fill(0.0f);
            const int offset = B + p * B;
            const int copyN = std::min(B, len - offset);
            for (int i = 0; i < copyN; ++i) re[i] = buf[offset + i];
            fft(re.data(), im.data(), false);
        }
        reset();
    }

    void reset() {
        headRing.fill(0.0f);
        blockPrev.fill(0.0f);
        blockCurr.fill(0.0f);
        tailOut.fill(0.0f);
        for (auto &a : fdlRe) a.fill(0.0f);
        for (auto &a : fdlIm) a.fill(0.0f);
        headPos = 0;
        blockPos = 0;
        fdlHead = 0;
    }

    inline float processSample(float x) {
        if (numParts > 0 && blockPos == 0) computeTailBlock();

        // Direct head FIR (0-sample latency)
        headRing[headPos] = x;
        float yHead = 0.0f;
        for (int j = 0; j < B; ++j) {
            yHead += head[j] * headRing[(headPos - j) & (B - 1)];
        }
        headPos = (headPos + 1) & (B - 1);

        float y = yHead;
        if (numParts > 0) {
            blockCurr[blockPos] = x;
            y += tailOut[blockPos];
            if (++blockPos == B) blockPos = 0;
        }
        return y;
    }

private:
    std::array<float, B> head{};
    std::array<float, B> headRing{};
    std::array<float, B> blockPrev{};
    std::array<float, B> blockCurr{};
    std::array<float, B> tailOut{};
    std::vector<std::array<float, N>> partRe, partIm;
    std::vector<std::array<float, N>> fdlRe, fdlIm;
    std::array<float, N> sumRe{}, sumIm{};
    std::array<int, N> bitRev{};
    std::array<float, N / 2> twCos{}, twSin{};
    int numParts = 0;
    int headPos = 0, blockPos = 0, fdlHead = 0;

    void initFFT() {
        for (int i = 0; i < N; ++i) {
            int r = 0, v = i;
            for (int b = 0; b < 8; ++b) { r = (r << 1) | (v & 1); v >>= 1; }
            bitRev[i] = r;
        }
        for (int i = 0; i < N / 2; ++i) {
            float ang = -2.0f * kPi * (float)i / (float)N;
            twCos[i] = std::cos(ang);
            twSin[i] = std::sin(ang);
        }
    }

    void fft(float *re, float *im, bool inverse) const {
        for (int i = 0; i < N; ++i) {
            int j = bitRev[i];
            if (i < j) {
                std::swap(re[i], re[j]);
                std::swap(im[i], im[j]);
            }
        }
        const float sign = inverse ? -1.0f : 1.0f;
        for (int len = 2; len <= N; len <<= 1) {
            int half = len >> 1;
            int step = N / len;
            for (int i = 0; i < N; i += len) {
                for (int j = 0; j < half; ++j) {
                    float wr = twCos[j * step];
                    float wi = sign * twSin[j * step];
                    int u = i + j, v = i + j + half;
                    float tr = re[v] * wr - im[v] * wi;
                    float ti = re[v] * wi + im[v] * wr;
                    re[v] = re[u] - tr;
                    im[v] = im[u] - ti;
                    re[u] += tr;
                    im[u] += ti;
                }
            }
        }
        if (inverse) {
            constexpr float invN = 1.0f / (float)N;
            for (int i = 0; i < N; ++i) { re[i] *= invN; im[i] *= invN; }
        }
    }

    void computeTailBlock() {
        auto &inRe = fdlRe[fdlHead];
        auto &inIm = fdlIm[fdlHead];
        std::memcpy(inRe.data(), blockPrev.data(), B * sizeof(float));
        std::memcpy(inRe.data() + B, blockCurr.data(), B * sizeof(float));
        inIm.fill(0.0f);
        fft(inRe.data(), inIm.data(), false);

        sumRe.fill(0.0f);
        sumIm.fill(0.0f);
        for (int p = 0; p < numParts; ++p) {
            int idx = fdlHead - p;
            if (idx < 0) idx += numParts;
            const auto &xr = fdlRe[idx];
            const auto &xi = fdlIm[idx];
            const auto &hr = partRe[p];
            const auto &hi = partIm[p];
            for (int k = 0; k < N; ++k) {
                sumRe[k] += xr[k] * hr[k] - xi[k] * hi[k];
                sumIm[k] += xr[k] * hi[k] + xi[k] * hr[k];
            }
        }
        fft(sumRe.data(), sumIm.data(), true);
        std::memcpy(tailOut.data(), sumRe.data() + B, B * sizeof(float));
        if (++fdlHead >= numParts) fdlHead = 0;
        blockPrev = blockCurr;
    }
};

// ============================================================================
// Stereo-Linked Soft-Knee Compressor with Parallel Mix
// ============================================================================
struct Compressor {
    double sr = 48000.0;
    float envDb = -90.0f;

    void prepare(double s) { sr = s; envDb = -90.0f; }

    void process(float *L, float *R, int n,
                 float thrDb, float ratio, float atkMs, float relMs, float gainDb, float mixPct) {
        const float atk = std::exp(-1.0f / (std::max(0.5f, atkMs) * 0.001f * (float)sr));
        const float rel = std::exp(-1.0f / (std::max(5.0f, relMs) * 0.001f * (float)sr));
        const float makeup = dbToLin(gainDb);
        const float wet = std::clamp(mixPct * 0.01f, 0.0f, 1.0f);
        const float dry = 1.0f - wet;
        const float r = std::max(1.0f, ratio);
        const float knee = 6.0f;

        for (int i = 0; i < n; ++i) {
            float peak = std::max(std::fabs(L[i]), std::fabs(R[i]));
            float inDb = linToDb(peak);
            float coeff = (inDb > envDb) ? atk : rel;
            envDb = coeff * envDb + (1.0f - coeff) * inDb;

            float over = envDb - thrDb;
            float grDb = 0.0f;
            if (over > knee * 0.5f) {
                grDb = over * (1.0f - 1.0f / r);
            } else if (over > -knee * 0.5f) {
                float t = over + knee * 0.5f;
                grDb = (1.0f - 1.0f / r) * (t * t) / (2.0f * knee);
            }
            float g = dbToLin(-grDb) * makeup;
            L[i] = L[i] * dry + (L[i] * g) * wet;
            R[i] = R[i] * dry + (R[i] * g) * wet;
        }
    }
};

// ============================================================================
// 2x-Oversampled Overdrive / Boost (0: Tube, 1: Klone, 2: Fuzz, 3: Dist, 4: Boost)
// ============================================================================
struct Overdrive {
    double sr = 48000.0;
    Biquad preHP[2], midBump[2], toneLP[2], aaLP[2];
    float prevIn[2] = {0, 0};
    float lastTone = -1.0f;
    int lastMode = -1;

    void prepare(double s) {
        sr = s;
        for (int c = 0; c < 2; ++c) {
            preHP[c].reset(); midBump[c].reset(); toneLP[c].reset(); aaLP[c].reset();
            aaLP[c].set(3, sr * 2.0, sr * 0.42, 0.0, 0.707);
            prevIn[c] = 0;
        }
        lastTone = -1.0f;
        lastMode = -1;
    }

    inline float shape(float x, float gain, int mode) const {
        if (mode == 0) { // Tube (asymmetric warm soft clip)
            float v = x * gain;
            return (v >= 0.0f) ? fastTanh(v) : fastTanh(v * 0.85f) * 1.05f;
        } else if (mode == 1) { // Klone (clean blend + germanium hard-soft clip)
            float v = x * gain * 0.9f;
            float clipped = std::clamp(fastTanh(v * 1.4f), -0.65f, 0.65f) * 1.15f;
            float cleanBlend = std::clamp(1.0f - (gain - 1.0f) / 20.0f, 0.15f, 0.65f);
            return x * cleanBlend + clipped * (1.0f - cleanBlend * 0.6f);
        } else if (mode == 2) { // Fuzz (high gain biased clip)
            float v = x * gain * 2.4f + 0.12f;
            return fastTanh(v * 1.6f) - 0.11f;
        } else if (mode == 3) { // Dist (tight silicon hard/soft clip)
            float v = x * gain * 1.55f;
            float s = (v >= 0.0f) ? fastTanh(v * 1.35f) : fastTanh(v * 1.1f);
            return std::clamp(s * 1.35f, -0.78f, 0.78f) * 0.92f;
        } else { // Boost (dynamic FET / treble clean-ish boost)
            float v = x * gain;
            return fastTanh(v * 0.72f) * 1.32f;
        }
    }

    void update(float tonePct, int mode) {
        if (std::fabs(tonePct - lastTone) < 0.2f && mode == lastMode) return;
        lastTone = tonePct;
        lastMode = mode;
        float t = std::clamp(tonePct * 0.01f, 0.0f, 1.0f);
        double hpFreq = (mode == 0) ? 260.0 : (mode == 1 ? 110.0 : (mode == 2 ? 85.0 : (mode == 3 ? 165.0 : 95.0)));
        double midDb = (mode == 0) ? 5.5 : (mode == 1 ? 2.5 : (mode == 2 ? -2.0 : (mode == 3 ? 1.8 : 2.8)));
        double midFreq = (mode == 4) ? 1400.0 : (mode == 3 ? 950.0 : 720.0);
        double lpFreq = (mode == 4)
            ? (2200.0 + std::pow(t, 1.3) * 12000.0)
            : (900.0 + std::pow(t, 1.7) * 7600.0);
        for (int c = 0; c < 2; ++c) {
            preHP[c].set(4, sr, hpFreq, 0.0, 0.707);
            midBump[c].set(1, sr, midFreq, midDb, 0.8);
            toneLP[c].set(3, sr, lpFreq, 0.0, 0.707);
        }
    }

    void process(float *L, float *R, int n, float drivePct, float tonePct, float levelDb, int mode) {
        mode = std::clamp(mode, 0, 4);
        update(tonePct, mode);
        float d = std::clamp(drivePct * 0.01f, 0.0f, 1.0f);
        float gain = (mode == 4) ? (1.0f + d * 4.0f) : (1.0f + d * d * 24.0f);
        float trim = (mode == 2) ? 0.55f : (mode == 3 ? 0.65f : (mode == 4 ? 0.88f : 0.75f));
        float lvl = dbToLin(levelDb) * trim;
        float *ch[2] = {L, R};

        for (int c = 0; c < 2; ++c) {
            float *buf = ch[c];
            for (int i = 0; i < n; ++i) {
                float x = midBump[c].run(preHP[c].run(buf[i]));
                // 2x oversampled nonlinearity
                float mid = 0.5f * (prevIn[c] + x);
                prevIn[c] = x;
                (void)aaLP[c].run(shape(mid, gain, mode));
                float y = aaLP[c].run(shape(x, gain, mode));
                buf[i] = toneLP[c].run(y) * lvl;
            }
        }
    }
};

// ============================================================================
// Stereo Modulation (0: Chorus, 1: Flanger, 2: Tremolo, 3: Phaser, 4: Vibrato, 5: Rotary)
// ============================================================================
struct Modulation {
    double sr = 48000.0;
    std::vector<float> bufL, bufR;
    int writePos = 0, mask = 0;
    float phase = 0.0f;
    float apState[2][4] = {};
    float phaserFb[2] = {0.0f, 0.0f};

    void prepare(double s) {
        sr = s;
        int sz = 1;
        while (sz < (int)(sr * 0.06) + 16) sz <<= 1;
        bufL.assign(sz, 0.0f);
        bufR.assign(sz, 0.0f);
        mask = sz - 1;
        writePos = 0;
        phase = 0.0f;
        std::memset(apState, 0, sizeof(apState));
        phaserFb[0] = phaserFb[1] = 0.0f;
    }

    inline float readFrac(const std::vector<float> &b, float delaySamples) const {
        float rp = (float)writePos - delaySamples;
        int i0 = (int)std::floor(rp);
        float frac = rp - (float)i0;
        float y0 = b[i0 & mask];
        float y1 = b[(i0 + 1) & mask];
        return y0 + frac * (y1 - y0);
    }

    inline float runPhaser4(int ch, float x, float lfo, float depth) {
        const float minF = 240.0f;
        const float maxF = 240.0f + 3200.0f * depth;
        const float fc = minF + lfo * (maxF - minF);
        const float t = std::tan(kPi * std::clamp(fc, 60.0f, (float)sr * 0.42f) / (float)sr);
        const float a = std::clamp((1.0f - t) / (1.0f + t), -0.95f, 0.95f);

        float v = x + phaserFb[ch] * (0.45f * depth);
        for (int s = 0; s < 4; ++s) {
            float y = -a * v + apState[ch][s];
            apState[ch][s] = v + a * y;
            v = y;
        }
        phaserFb[ch] = std::clamp(v, -2.0f, 2.0f);
        return 0.5f * (x + v); // 50/50 blend yields deep notches at Mix = 100%
    }

    void process(float *L, float *R, int n, int mode, float rateHz, float depthPct, float mixPct) {
        if (bufL.empty()) return;
        mode = std::clamp(mode, 0, 5);
        const float inc = 2.0f * kPi * std::clamp(rateHz, 0.05f, 12.0f) / (float)sr;
        const float depth = std::clamp(depthPct * 0.01f, 0.0f, 1.0f);
        const float wet = std::clamp(mixPct * 0.01f, 0.0f, 1.0f);
        const float dry = 1.0f - wet;

        for (int i = 0; i < n; ++i) {
            float lfoL = 0.5f + 0.5f * std::sin(phase);
            float lfoR = 0.5f + 0.5f * std::sin(phase + (mode == 5 ? 2.0943951f : kPi * 0.5f));
            phase += inc;
            if (phase >= 2.0f * kPi) phase -= 2.0f * kPi;

            float inL = L[i], inR = R[i];

            if (mode == 2) { // Tremolo
                float gL = 1.0f - depth * (1.0f - lfoL);
                float gR = 1.0f - depth * (1.0f - (0.5f * lfoL + 0.5f * lfoR));
                L[i] = inL * dry + (inL * gL) * wet;
                R[i] = inR * dry + (inR * gR) * wet;
            } else if (mode == 3) { // 4-Stage Stereo Phaser
                float pL = runPhaser4(0, inL, lfoL, depth);
                float pR = runPhaser4(1, inR, lfoR, depth);
                L[i] = inL * dry + pL * wet;
                R[i] = inR * dry + pR * wet;
            } else if (mode == 5) { // Rotary (Leslie doppler + stereo AM swirl)
                float dMsL = 2.8f + lfoL * (1.9f * depth);
                float dMsR = 2.8f + lfoR * (1.9f * depth);
                float wL = readFrac(bufL, dMsL * 0.001f * (float)sr);
                float wR = readFrac(bufR, dMsR * 0.001f * (float)sr);
                bufL[writePos] = inL;
                bufR[writePos] = inR;
                writePos = (writePos + 1) & mask;
                float gL = 1.0f - 0.58f * depth * (1.0f - lfoL);
                float gR = 1.0f - 0.58f * depth * (1.0f - lfoR);
                L[i] = inL * dry + (wL * gL) * wet;
                R[i] = inR * dry + (wR * gR) * wet;
            } else {
                float dMsL, dMsR, fb;
                if (mode == 0) { // Chorus
                    dMsL = 6.5f + lfoL * (6.5f * depth);
                    dMsR = 6.5f + lfoR * (6.5f * depth);
                    fb = 0.12f;
                } else if (mode == 1) { // Flanger
                    dMsL = 0.6f + lfoL * (4.5f * depth);
                    dMsR = 0.6f + lfoR * (4.5f * depth);
                    fb = 0.48f;
                } else { // Vibrato (pure pitch warble, no comb feedback)
                    dMsL = 1.8f + lfoL * (5.2f * depth);
                    dMsR = 1.8f + lfoR * (5.2f * depth);
                    fb = 0.0f;
                }
                float wL = readFrac(bufL, dMsL * 0.001f * (float)sr);
                float wR = readFrac(bufR, dMsR * 0.001f * (float)sr);
                bufL[writePos] = inL + wL * fb;
                bufR[writePos] = inR + wR * fb;
                writePos = (writePos + 1) & mask;
                L[i] = inL * dry + wL * wet;
                R[i] = inR * dry + wR * wet;
            }
        }
    }
};

// ============================================================================
// Stereo Delay (0: Digital, 1: Tape, 2: Ping-Pong, 3: Analog, 4: Slap)
// ============================================================================
struct StereoDelay {
    double sr = 48000.0;
    std::vector<float> bufL, bufR;
    int writePos = 0, size = 0;
    float smoothSamples = 17280.0f;
    float wowPhase = 0.0f;
    Biquad lpL, lpR, hpL, hpR;
    float lastTone = -1.0f;
    int lastMode = -1;

    void prepare(double s) {
        sr = s;
        size = (int)(sr * 1.5) + 16;
        bufL.assign(size, 0.0f);
        bufR.assign(size, 0.0f);
        writePos = 0;
        smoothSamples = (float)(0.36 * sr);
        lpL.reset(); lpR.reset(); hpL.reset(); hpR.reset();
        hpL.set(4, sr, 95.0, 0.0, 0.707);
        hpR.set(4, sr, 95.0, 0.0, 0.707);
        lastTone = -1.0f;
        lastMode = -1;
    }

    inline float read(const std::vector<float> &b, float delay) const {
        float rp = (float)writePos - delay;
        while (rp < 0.0f) rp += (float)size;
        while (rp >= (float)size) rp -= (float)size;
        int i0 = (int)rp;
        int i1 = (i0 + 1 < size) ? (i0 + 1) : 0;
        float f = rp - (float)i0;
        return b[i0] + f * (b[i1] - b[i0]);
    }

    void process(float *L, float *R, int n, int mode, float timeMs, float fdbkPct, float toneHz, float mixPct) {
        if (size <= 0) return;
        mode = std::clamp(mode, 0, 4);
        const float effTone = (mode == 3) ? std::min(toneHz, 3200.0f) : toneHz;
        if (std::fabs(effTone - lastTone) > 10.0f || mode != lastMode) {
            lastTone = effTone;
            lastMode = mode;
            lpL.set(3, sr, effTone, 0.0, 0.707);
            lpR.set(3, sr, effTone, 0.0, 0.707);
        }
        const float effMs = (mode == 4) ? std::clamp(timeMs, 40.0f, 220.0f) : timeMs;
        const float target = std::clamp(effMs * 0.001f * (float)sr, 16.0f, (float)(size - 8));
        const float fbCap = (mode == 4) ? 0.45f : 0.94f;
        const float fb = std::clamp(fdbkPct * 0.01f, 0.0f, fbCap);
        const float wet = std::clamp(mixPct * 0.01f, 0.0f, 1.0f);
        const float dry = 1.0f - wet * 0.5f;
        const float sm = 1.0f - std::exp(-1.0f / (0.04f * (float)sr));
        const float wowInc = 2.0f * kPi * (mode == 3 ? 0.48f : 0.65f) / (float)sr;
        const float stereoOff = (mode == 4) ? (0.014f * (float)sr) : 0.0f;

        for (int i = 0; i < n; ++i) {
            smoothSamples += (target - smoothSamples) * sm;
            float mod = 0.0f;
            if (mode == 1) { // Tape wow/flutter
                mod = std::sin(wowPhase) * (0.0014f * (float)sr);
                wowPhase += wowInc;
                if (wowPhase >= 2.0f * kPi) wowPhase -= 2.0f * kPi;
            } else if (mode == 3) { // Analog BBD subtle clock drift
                mod = std::sin(wowPhase) * (0.00055f * (float)sr);
                wowPhase += wowInc;
                if (wowPhase >= 2.0f * kPi) wowPhase -= 2.0f * kPi;
            }
            float dL = std::clamp(smoothSamples + mod, 8.0f, (float)(size - 4));
            float dR = std::clamp(smoothSamples - mod + stereoOff, 8.0f, (float)(size - 4));

            float tapL = read(bufL, dL);
            float tapR = read(bufR, dR);

            float fL = lpL.run(tapL);
            float fR = lpR.run(tapR);
            if (mode == 1) {
                fL = fastTanh(hpL.run(fL) * 1.15f);
                fR = fastTanh(hpR.run(fR) * 1.15f);
            } else if (mode == 3) { // BBD compander saturation
                fL = fastTanh(fL * 1.08f) * 0.94f;
                fR = fastTanh(fR * 1.08f) * 0.94f;
            }

            float inL = L[i], inR = R[i];
            if (mode == 2) { // Ping-Pong
                float mono = 0.5f * (inL + inR);
                bufL[writePos] = mono + fR * fb;
                bufR[writePos] = fL * fb;
            } else {
                bufL[writePos] = inL + fL * fb;
                bufR[writePos] = inR + fR * fb;
            }
            if (++writePos >= size) writePos = 0;

            L[i] = inL * dry + tapL * wet;
            R[i] = inR * dry + tapR * wet;
        }
    }
};

// ============================================================================
// Dual-Tap Hann-Windowed Octave Pitch Shifter Helper (used by Octave & Shimmer)
// ============================================================================
struct PitchShiftTap {
    std::vector<float> buf;
    int mask = 0;
    int wp = 0;
    float winSamples = 2304.0f;
    float minDelay = 16.0f;
    float phase = 0.0f;

    void prepare(double sr, float windowMs = 48.0f) {
        winSamples = std::max(128.0f, (float)(sr * windowMs * 0.001));
        int need = (int)winSamples + 64;
        int sz = 1;
        while (sz < need) sz <<= 1;
        buf.assign(sz, 0.0f);
        mask = sz - 1;
        wp = 0;
        phase = 0.0f;
    }

    void reset() {
        std::fill(buf.begin(), buf.end(), 0.0f);
        wp = 0;
        phase = 0.0f;
    }

    inline float readFrac(float delaySamples) const {
        float rp = (float)wp - delaySamples;
        int i0 = (int)std::floor(rp);
        float frac = rp - (float)i0;
        float y0 = buf[i0 & mask];
        float y1 = buf[(i0 + 1) & mask];
        return y0 + frac * (y1 - y0);
    }

    // up == true -> +1 octave (2x), up == false -> -1 octave (0.5x)
    inline float processSample(float x, bool up) {
        if (buf.empty()) return x;
        buf[wp] = x;

        const float inc = (up ? 1.0f : 0.5f) / winSamples;
        float p1 = phase;
        float p2 = phase + 0.5f;
        if (p2 >= 1.0f) p2 -= 1.0f;

        const float d1 = minDelay + (up ? (1.0f - p1) : p1) * winSamples;
        const float d2 = minDelay + (up ? (1.0f - p2) : p2) * winSamples;

        const float w1 = 0.5f * (1.0f - std::cos(2.0f * kPi * p1));
        const float w2 = 1.0f - w1;

        float y = readFrac(d1) * w1 + readFrac(d2) * w2;

        phase += inc;
        if (phase >= 1.0f) phase -= 1.0f;
        wp = (wp + 1) & mask;
        return y;
    }
};

// ============================================================================
// 8-Channel Hadamard FDN Stereo Reverb (0: Room, 1: Plate, 2: Hall, 3: Spring, 4: Shimmer)
// ============================================================================
struct FDNReverb {
    static constexpr int M = 8;
    double sr = 48000.0;
    std::array<std::vector<float>, M> lines;
    std::array<int, M> pos{}, len{};
    std::array<float, M> dampState{};
    std::vector<float> preL, preR;
    int prePos = 0, preSize = 0;
    int lastMode = -1;
    // Allpass diffusers for smooth stereo onset
    std::array<std::vector<float>, 4> apBuf;
    std::array<int, 4> apPos{};
    // Shimmer octave feedback voice
    PitchShiftTap shimmerTap;
    float shimmerLP = 0.0f;
    float shimmerHP = 0.0f;
    float dcX[2] = {0.0f, 0.0f};
    float dcY[2] = {0.0f, 0.0f};

    void prepare(double s) {
        sr = s;
        preSize = (int)(sr * 0.15) + 16;
        preL.assign(preSize, 0.0f);
        preR.assign(preSize, 0.0f);
        prePos = 0;

        static constexpr int apBase[4] = {142, 107, 379, 277};
        for (int i = 0; i < 4; ++i) {
            int sz = std::max(16, (int)(apBase[i] * (sr / 48000.0)));
            apBuf[i].assign(sz, 0.0f);
            apPos[i] = 0;
        }

        // Max size for Hall / Shimmer mode
        static constexpr int maxBase[M] = {1699, 1949, 2237, 2551, 2887, 3253, 3637, 4051};
        for (int i = 0; i < M; ++i) {
            int sz = std::max(64, (int)(maxBase[i] * (sr / 48000.0)) + 16);
            lines[i].assign(sz, 0.0f);
            pos[i] = 0;
            dampState[i] = 0.0f;
        }
        shimmerTap.prepare(sr, 52.0f);
        shimmerLP = 0.0f;
        shimmerHP = 0.0f;
        dcX[0] = dcX[1] = dcY[0] = dcY[1] = 0.0f;
        lastMode = -1;
        setMode(1);
    }

    void reset() {
        std::fill(preL.begin(), preL.end(), 0.0f);
        std::fill(preR.begin(), preR.end(), 0.0f);
        prePos = 0;
        for (int i = 0; i < 4; ++i) {
            std::fill(apBuf[i].begin(), apBuf[i].end(), 0.0f);
            apPos[i] = 0;
        }
        for (int i = 0; i < M; ++i) {
            std::fill(lines[i].begin(), lines[i].end(), 0.0f);
            pos[i] = 0;
            dampState[i] = 0.0f;
        }
        shimmerTap.reset();
        shimmerLP = 0.0f;
        shimmerHP = 0.0f;
        dcX[0] = dcX[1] = dcY[0] = dcY[1] = 0.0f;
    }

    void setMode(int mode) {
        mode = std::clamp(mode, 0, 4);
        if (mode == lastMode) return;
        lastMode = mode;
        static constexpr int base[5][M] = {
            { 613,  739,  881, 1031, 1187, 1361, 1543, 1733}, // Room
            {1069, 1249, 1451, 1667, 1901, 2143, 2411, 2689}, // Plate
            {1699, 1949, 2237, 2551, 2887, 3253, 3637, 4051}, // Hall
            { 439,  521,  617,  733,  859,  997, 1153, 1321}, // Spring (bouncy tight tank)
            {1699, 1949, 2237, 2551, 2887, 3253, 3637, 4051}, // Shimmer (Hall + octave feedback)
        };
        for (int i = 0; i < M; ++i) {
            int l = std::max(32, (int)(base[mode][i] * (sr / 48000.0)));
            len[i] = std::min(l, (int)lines[i].size() - 1);
            if (pos[i] >= len[i]) pos[i] = 0;
        }
        if (mode != 4) {
            shimmerTap.reset();
            shimmerLP = 0.0f;
            shimmerHP = 0.0f;
        }
    }

    inline float runAP(int idx, float x, float g = 0.55f) {
        auto &b = apBuf[idx];
        int p = apPos[idx];
        float d = b[p];
        float v = x - g * d;
        b[p] = v;
        if (++p >= (int)b.size()) p = 0;
        apPos[idx] = p;
        return d + g * v;
    }

    inline float dcBlock(int ch, float x) {
        // Gentle ~20 Hz DC blocker prevents low-frequency / DC buildup in long tails
        float y = x - dcX[ch] + 0.997f * dcY[ch];
        dcX[ch] = x;
        dcY[ch] = y;
        return y;
    }

    void process(float *L, float *R, int n, int mode, float decaySec, float preDelayMs, float dampHz, float mixPct) {
        if (preSize <= 0) return;
        mode = std::clamp(mode, 0, 4);
        setMode(mode);

        const float t60 = std::clamp(decaySec, 0.15f, 8.5f);
        const float dampCoeff = std::exp(-2.0f * kPi * std::clamp(dampHz, 500.0f, 16000.0f) / (float)sr);
        const int preSamps = std::clamp((int)(preDelayMs * 0.001f * (float)sr), 1, preSize - 2);
        const float wet = std::clamp(mixPct * 0.01f, 0.0f, 1.0f);
        const float dry = 1.0f - wet * 0.45f;
        const float apG = (mode == 3) ? 0.68f : 0.55f; // Higher chirp diffusion for Spring drip
        // Cap per-pass feedback strictly < 1 so short tanks (Room/Spring) and Shimmer always decay cleanly
        const float gCap = (mode == 0 || mode == 3) ? 0.985f : (mode == 4 ? 0.978f : 0.988f);
        const float shimLpCoeff = std::exp(-2.0f * kPi * 4200.0f / (float)sr);
        const float shimHpCoeff = std::exp(-2.0f * kPi * 260.0f / (float)sr);
        constexpr float invSqrt8 = 0.35355339f;
        constexpr float shimMix = 0.11f; // Convex blend preserves passivity: ||(1-a)h + a*s|| <= ||h|| < ||lines||

        float g[M];
        for (int i = 0; i < M; ++i) {
            g[i] = std::min(gCap, std::pow(10.0f, -3.0f * (float)len[i] / (t60 * (float)sr)));
        }

        for (int i = 0; i < n; ++i) {
            float inL = L[i], inR = R[i];
            int rp = prePos - preSamps;
            if (rp < 0) rp += preSize;
            float pL = preL[rp], pR = preR[rp];
            preL[prePos] = inL;
            preR[prePos] = inR;
            if (++prePos >= preSize) prePos = 0;

            float dL = runAP(1, runAP(0, dcBlock(0, pL), apG), apG);
            float dR = runAP(3, runAP(2, dcBlock(1, pR), apG), apG);

            float x[M];
            for (int k = 0; k < M; ++k) {
                float s = lines[k][pos[k]];
                dampState[k] = (1.0f - dampCoeff) * s + dampCoeff * dampState[k];
                x[k] = dampState[k] * g[k];
            }

            // 8x8 Walsh-Hadamard orthogonal feedback matrix (energy-preserving: ||h||_2 == ||x||_2)
            float a0 = x[0] + x[1], a1 = x[0] - x[1];
            float a2 = x[2] + x[3], a3 = x[2] - x[3];
            float a4 = x[4] + x[5], a5 = x[4] - x[5];
            float a6 = x[6] + x[7], a7 = x[6] - x[7];

            float b0 = a0 + a2, b1 = a1 + a3, b2 = a0 - a2, b3 = a1 - a3;
            float b4 = a4 + a6, b5 = a5 + a7, b6 = a4 - a6, b7 = a5 - a7;

            float h[M] = {
                (b0 + b4) * invSqrt8, (b1 + b5) * invSqrt8, (b2 + b6) * invSqrt8, (b3 + b7) * invSqrt8,
                (b0 - b4) * invSqrt8, (b1 - b5) * invSqrt8, (b2 - b6) * invSqrt8, (b3 - b7) * invSqrt8
            };

            const float outL = (x[0] + x[2] - x[4] + x[6]) * 0.44f;
            const float outR = (x[1] - x[3] + x[5] + x[7]) * 0.44f;

            // Strictly passive Shimmer feedback: convex blend with Cauchy-Schwarz bounded octave tap
            float shimVec = 0.0f;
            if (mode == 4) {
                const float tankProj = (x[0] + x[1] + x[2] - x[3] - x[4] + x[5] + x[6] + x[7]) * invSqrt8;
                float rawShim = shimmerTap.processSample(tankProj, true);
                shimmerLP = (1.0f - shimLpCoeff) * rawShim + shimLpCoeff * shimmerLP;
                shimmerHP = (1.0f - shimHpCoeff) * shimmerLP + shimHpCoeff * shimmerHP;
                const float bandShim = shimmerLP - shimmerHP; // ~260 Hz .. 4.2 kHz silky halo
                // Gentle saturation + strict unit-norm distribution across all 8 lines
                const float limited = 1.2f * fastTanh(bandShim / 1.2f);
                shimVec = limited * invSqrt8;
                for (int k = 0; k < M; ++k) {
                    const float sign = (k & 2) ? -1.0f : 1.0f; // Diffuse across modes, avoids DC pole
                    h[k] = h[k] * (1.0f - shimMix) + (sign * shimVec) * shimMix;
                }
            }

            const float injL = dL * 0.28f;
            const float injR = dR * 0.28f;
            for (int k = 0; k < M; ++k) {
                const float v = h[k] + ((k & 1) ? injR : injL);
                // Smooth soft ceiling prevents harsh digital rail clipping on hot sustained signals
                lines[k][pos[k]] = 1.5f * fastTanh(v / 1.5f);
                if (++pos[k] >= len[k]) pos[k] = 0;
            }

            L[i] = inL * dry + outL * wet;
            R[i] = inR * dry + outR * wet;
        }
    }
};

// ============================================================================
// 7-Band Stereo Graphic EQ (100, 200, 400, 800, 1.6k, 3.2k, 6.4k Hz + Level)
// ============================================================================
struct GraphicEQ7 {
    static constexpr int kBands = 7;
    double sr = 48000.0;
    Biquad filt[2][kBands];
    float lastGains[kBands] = {99, 99, 99, 99, 99, 99, 99};

    void prepare(double s) {
        sr = (s > 1000.0) ? s : 48000.0;
        for (int c = 0; c < 2; ++c) {
            for (int b = 0; b < kBands; ++b) filt[c][b].reset();
        }
        std::fill(std::begin(lastGains), std::end(lastGains), 99.0f);
    }

    void process(float *L, float *R, int n, const float gainsDb[kBands], float levelDb) {
        static constexpr double kFreqs[kBands] = {100.0, 200.0, 400.0, 800.0, 1600.0, 3200.0, 6400.0};
        for (int b = 0; b < kBands; ++b) {
            float g = std::clamp(gainsDb[b], -12.0f, 12.0f);
            if (std::fabs(g - lastGains[b]) > 0.02f) {
                lastGains[b] = g;
                for (int c = 0; c < 2; ++c) {
                    filt[c][b].set(1, sr, kFreqs[b], g, 1.41);
                }
            }
        }
        const float lvl = dbToLin(std::clamp(levelDb, -12.0f, 12.0f));
        for (int i = 0; i < n; ++i) {
            float xL = L[i], xR = R[i];
            for (int b = 0; b < kBands; ++b) {
                if (std::fabs(lastGains[b]) > 0.05f) {
                    xL = filt[0][b].run(xL);
                    xR = filt[1][b].run(xR);
                }
            }
            L[i] = xL * lvl;
            R[i] = xR * lvl;
        }
    }
};

// ============================================================================
// Stereo Octave / Pitch Shifter (0: Sub -1, 1: Oct +1, 2: Dual)
// ============================================================================
struct OctaveShifter {
    double sr = 48000.0;
    PitchShiftTap subTap[2], upTap[2];
    Biquad toneLP[2];
    float lastTone = -1.0f;

    void prepare(double s) {
        sr = (s > 1000.0) ? s : 48000.0;
        for (int c = 0; c < 2; ++c) {
            subTap[c].prepare(sr, 52.0f);
            upTap[c].prepare(sr, 42.0f);
            toneLP[c].reset();
        }
        lastTone = -1.0f;
    }

    void process(float *L, float *R, int n, int mode, float dryPct, float octPct, float toneHz) {
        mode = std::clamp(mode, 0, 2);
        const float tHz = std::clamp(toneHz, 800.0f, 12000.0f);
        if (std::fabs(tHz - lastTone) > 15.0f) {
            lastTone = tHz;
            for (int c = 0; c < 2; ++c) toneLP[c].set(3, sr, tHz, 0.0, 0.707);
        }
        const float dryG = std::clamp(dryPct * 0.01f, 0.0f, 1.0f);
        const float octG = std::clamp(octPct * 0.01f, 0.0f, 1.0f);

        for (int i = 0; i < n; ++i) {
            float inL = L[i], inR = R[i];
            float wetL = 0.0f, wetR = 0.0f;
            if (mode == 0) { // Sub -1
                wetL = subTap[0].processSample(inL, false);
                wetR = subTap[1].processSample(inR, false);
            } else if (mode == 1) { // Oct +1
                wetL = upTap[0].processSample(inL, true);
                wetR = upTap[1].processSample(inR, true);
            } else { // Dual (-1 & +1)
                wetL = 0.58f * subTap[0].processSample(inL, false) + 0.52f * upTap[0].processSample(inL, true);
                wetR = 0.58f * subTap[1].processSample(inR, false) + 0.52f * upTap[1].processSample(inR, true);
            }
            wetL = toneLP[0].run(wetL);
            wetR = toneLP[1].run(wetR);
            L[i] = inL * dryG + wetL * octG;
            R[i] = inR * dryG + wetR * octG;
        }
    }
};

// ============================================================================
// Stereo Auto-Wah / Envelope Filter (0: Env Up, 1: Env Down, 2: LFO Sweep)
// ============================================================================
struct AutoWah {
    double sr = 48000.0;
    float env = 0.0f;
    float lfoPhase = 0.0f;
    float ic1eq[2] = {0.0f, 0.0f};
    float ic2eq[2] = {0.0f, 0.0f};

    void prepare(double s) {
        sr = (s > 1000.0) ? s : 48000.0;
        env = 0.0f;
        lfoPhase = 0.0f;
        ic1eq[0] = ic1eq[1] = 0.0f;
        ic2eq[0] = ic2eq[1] = 0.0f;
    }

    // Cytomic / trapezoidal ZDF SVF: unconditionally stable at any cutoff & Q
    inline float runSVF(int ch, float x, float g, float k) {
        const float a1 = 1.0f / (1.0f + g * (g + k));
        const float a2 = g * a1;
        const float a3 = g * a2;
        const float v3 = x - ic2eq[ch];
        const float v1 = a1 * ic1eq[ch] + a2 * v3;
        const float v2 = ic2eq[ch] + a2 * ic1eq[ch] + a3 * v3;
        ic1eq[ch] = 2.0f * v1 - ic1eq[ch];
        ic2eq[ch] = 2.0f * v2 - ic2eq[ch];
        // Blend band-pass (classic quack) with a touch of low-pass (warm bottom end)
        return v1 * (1.0f + 0.35f * k) + v2 * 0.25f;
    }

    void process(float *L, float *R, int n, int mode, float sensPct, float resoPct, float rangePct, float mixPct) {
        mode = std::clamp(mode, 0, 2);
        const float sens = std::clamp(sensPct * 0.01f, 0.0f, 1.0f);
        const float reso = std::clamp(resoPct * 0.01f, 0.1f, 0.95f);
        const float range = std::clamp(rangePct * 0.01f, 0.0f, 1.0f);
        const float wet = std::clamp(mixPct * 0.01f, 0.0f, 1.0f);
        const float dry = 1.0f - wet;

        const float k = 2.0f - 1.72f * reso; // 1.83 (gentle) down to 0.36 (vocal quack)
        const float atk = std::exp(-1.0f / (0.005f * (float)sr));
        const float rel = std::exp(-1.0f / (0.085f * (float)sr));
        const float lfoRateHz = 0.2f + sens * 5.8f;
        const float lfoInc = 2.0f * kPi * lfoRateHz / (float)sr;
        const float fMin = 220.0f;
        const float fMax = fMin + range * 3800.0f;
        const float envScale = 1.5f + sens * 14.0f;

        for (int i = 0; i < n; ++i) {
            float inL = L[i], inR = R[i];
            float mod = 0.0f;
            if (mode == 2) {
                mod = 0.5f + 0.5f * std::sin(lfoPhase);
                lfoPhase += lfoInc;
                if (lfoPhase >= 2.0f * kPi) lfoPhase -= 2.0f * kPi;
            } else {
                float a = std::max(std::fabs(inL), std::fabs(inR));
                env = (a > env) ? (atk * env + (1.0f - atk) * a) : (rel * env + (1.0f - rel) * a);
                float e = std::clamp(env * envScale, 0.0f, 1.0f);
                mod = (mode == 0) ? e : (1.0f - e);
            }
            // Exponential frequency sweep feels natural to guitarists
            float fc = fMin * std::pow(fMax / fMin, mod);
            fc = std::clamp(fc, 80.0f, (float)sr * 0.42f);
            float g = std::tan(kPi * fc / (float)sr);

            float yL = std::clamp(runSVF(0, inL, g, k), -3.0f, 3.0f);
            float yR = std::clamp(runSVF(1, inR, g, k), -3.0f, 3.0f);
            L[i] = inL * dry + yL * wet;
            R[i] = inR * dry + yR * wet;
        }
    }
};

// ============================================================================
// Lo-Fi / Vintage Tape (saturation, sample-rate/bit crush, wobble, tone)
// ============================================================================
struct LoFiTape {
    double sr = 48000.0;
    std::vector<float> bufL, bufR;
    int wp = 0, mask = 0;
    float p1 = 0.0f, p2 = 0.0f;
    float holdCnt = 0.0f;
    float holdL = 0.0f, holdR = 0.0f;
    Biquad lp[2], hp[2];
    float lastTone = -1.0f;
    float lastCrush = -1.0f;

    void prepare(double s) {
        sr = (s > 1000.0) ? s : 48000.0;
        int sz = 1;
        while (sz < (int)(sr * 0.05) + 16) sz <<= 1;
        bufL.assign(sz, 0.0f);
        bufR.assign(sz, 0.0f);
        mask = sz - 1;
        wp = 0;
        p1 = p2 = 0.0f;
        holdCnt = 0.0f;
        holdL = holdR = 0.0f;
        for (int c = 0; c < 2; ++c) { lp[c].reset(); hp[c].reset(); }
        lastTone = -1.0f;
        lastCrush = -1.0f;
    }

    inline float readFrac(const std::vector<float> &b, float d) const {
        float rp = (float)wp - d;
        int i0 = (int)std::floor(rp);
        float f = rp - (float)i0;
        return b[i0 & mask] + f * (b[(i0 + 1) & mask] - b[i0 & mask]);
    }

    void process(float *L, float *R, int n, float drivePct, float crushPct, float wobblePct, float toneHz, float mixPct) {
        if (bufL.empty()) return;
        const float drive = std::clamp(drivePct * 0.01f, 0.0f, 1.0f);
        const float crush = std::clamp(crushPct * 0.01f, 0.0f, 1.0f);
        const float wobble = std::clamp(wobblePct * 0.01f, 0.0f, 1.0f);
        const float tHz = std::clamp(toneHz, 600.0f, 12000.0f);
        const float wet = std::clamp(mixPct * 0.01f, 0.0f, 1.0f);
        const float dry = 1.0f - wet;

        if (std::fabs(tHz - lastTone) > 15.0f || std::fabs(crush - lastCrush) > 0.02f) {
            lastTone = tHz;
            lastCrush = crush;
            const double hpFreq = 45.0 + crush * 220.0;
            for (int c = 0; c < 2; ++c) {
                lp[c].set(3, sr, tHz, 0.0, 0.707);
                hp[c].set(4, sr, hpFreq, 0.0, 0.707);
            }
        }

        const float satG = 1.0f + drive * 6.0f;
        const float satTrim = 1.0f / (1.0f + drive * 0.55f);
        // Sample rate hold factor (1x .. 16x) and bit quantization (16-bit down to ~3.5-bit)
        const float srFactor = 1.0f + crush * crush * 15.0f;
        const float bits = 16.0f - crush * 12.2f;
        const float levels = std::pow(2.0f, bits);
        const float inc1 = 2.0f * kPi * 0.72f / (float)sr;
        const float inc2 = 2.0f * kPi * 3.15f / (float)sr;
        const float baseD = 0.008f * (float)sr;
        const float wobDepth = wobble * 0.0042f * (float)sr;

        for (int i = 0; i < n; ++i) {
            float inL = L[i], inR = R[i];
            bufL[wp] = inL;
            bufR[wp] = inR;

            // Dual slow wow + fast flutter modulation for organic cassette drift
            float modL = (std::sin(p1) * 0.75f + std::sin(p2) * 0.25f) * wobDepth;
            float modR = (std::sin(p1 + 0.55f) * 0.75f + std::sin(p2 + 1.1f) * 0.25f) * wobDepth;
            p1 += inc1; if (p1 >= 2.0f * kPi) p1 -= 2.0f * kPi;
            p2 += inc2; if (p2 >= 2.0f * kPi) p2 -= 2.0f * kPi;

            float xL = readFrac(bufL, std::clamp(baseD + modL, 2.0f, (float)mask - 4.0f));
            float xR = readFrac(bufR, std::clamp(baseD + modR, 2.0f, (float)mask - 4.0f));
            wp = (wp + 1) & mask;

            // Warm asymmetric tape saturation
            xL = fastTanh(xL * satG + 0.04f * drive) * satTrim;
            xR = fastTanh(xR * satG + 0.04f * drive) * satTrim;

            // Sample-rate & bit crush (only active when crush > 0.5%)
            if (crush > 0.005f) {
                holdCnt += 1.0f;
                if (holdCnt >= srFactor) {
                    holdCnt -= srFactor;
                    holdL = std::round(xL * levels) / levels;
                    holdR = std::round(xR * levels) / levels;
                }
                xL = holdL;
                xR = holdR;
            }

            // Band-limiting tone filters
            xL = lp[0].run(hp[0].run(xL));
            xR = lp[1].run(hp[1].run(xR));

            L[i] = inL * dry + xL * wet;
            R[i] = inR * dry + xR * wet;
        }
    }
};

// ============================================================================
// Stereo Mode & Mid/Side Widener (0: Mono, 1: Stereo, 2: Wide ADT Doubler)
// ============================================================================
struct StereoWidener {
    double sr = 48000.0;
    std::vector<float> bufR;
    int wp = 0, mask = 0;
    float lfoPhase = 0.0f;
    float wideSmooth = 0.0f;

    void prepare(double s) {
        sr = (s > 1000.0) ? s : 48000.0;
        int sz = 1;
        while (sz < (int)(sr * 0.04) + 16) sz <<= 1;
        bufR.assign(sz, 0.0f);
        mask = sz - 1;
        reset();
    }

    void reset() {
        std::fill(bufR.begin(), bufR.end(), 0.0f);
        wp = 0;
        lfoPhase = 0.0f;
        wideSmooth = 0.0f;
    }

    inline float readFrac(float d) const {
        float rp = (float)wp - d;
        int i0 = (int)std::floor(rp);
        float f = rp - (float)i0;
        return bufR[i0 & mask] + f * (bufR[(i0 + 1) & mask] - bufR[i0 & mask]);
    }

    void process(float *L, float *R, int n, int mode, float widthPct) {
        if (bufR.empty()) return;
        mode = std::clamp(mode, 0, 2);
        const float width = (mode == 0) ? 0.0f : std::clamp(widthPct * 0.01f, 0.0f, 2.0f);
        const float wideTarget = (mode == 2) ? 1.0f : 0.0f;
        const float sm = 1.0f - std::exp(-1.0f / (0.015f * (float)sr));
        const float lfoInc = 2.0f * kPi * 0.36f / (float)sr;
        const float baseD = 0.0115f * (float)sr;
        const float depthD = 0.00085f * (float)sr;

        for (int i = 0; i < n; ++i) {
            float l = L[i], r = R[i];
            bufR[wp] = r;
            float d = std::clamp(baseD + std::sin(lfoPhase) * depthD, 2.0f, (float)mask - 4.0f);
            float dblR = readFrac(d);
            wp = (wp + 1) & mask;
            lfoPhase += lfoInc;
            if (lfoPhase >= 2.0f * kPi) lfoPhase -= 2.0f * kPi;

            wideSmooth += (wideTarget - wideSmooth) * sm;
            if (wideSmooth > 0.0005f) {
                r = r * (1.0f - wideSmooth) + dblR * wideSmooth;
            }

            if (mode == 0) {
                float mono = 0.5f * (l + r);
                L[i] = mono;
                R[i] = mono;
            } else {
                float mid = 0.5f * (l + r);
                float side = 0.5f * (l - r) * width;
                L[i] = mid + side;
                R[i] = mid - side;
            }
        }
    }
};

// ============================================================================
// Chromatic Guitar Tuner (YIN Pitch Detector, lock-free UI readout)
// ============================================================================
struct ChromaticTuner {
    static constexpr int kWin = 1024;
    static constexpr int kBuf = 2048;
    double sr = 48000.0;
    std::array<float, kBuf> ring{};
    std::array<float, kBuf> work{};
    std::array<float, 900> diff{};
    int wp = 0;
    int hopCount = 0;

    std::atomic<bool> enabled{false};
    std::atomic<bool> mute{false};
    std::atomic<float> freqHz{0.0f};
    std::atomic<float> clarity{0.0f};

    void prepare(double s) {
        sr = (s > 1000.0) ? s : 48000.0;
        reset();
    }

    void reset() {
        ring.fill(0.0f);
        wp = 0;
        hopCount = 0;
        freqHz.store(0.0f, std::memory_order_relaxed);
        clarity.store(0.0f, std::memory_order_relaxed);
    }

    void setEnabled(bool on, bool muteOut) {
        enabled.store(on, std::memory_order_release);
        mute.store(on && muteOut, std::memory_order_release);
        if (!on) {
            freqHz.store(0.0f, std::memory_order_relaxed);
            clarity.store(0.0f, std::memory_order_relaxed);
        }
    }

    void push(const float *L, const float *R, int n) {
        if (!enabled.load(std::memory_order_acquire)) return;
        for (int i = 0; i < n; ++i) {
            ring[wp] = 0.5f * (L[i] + R[i]);
            wp = (wp + 1) & (kBuf - 1);
            if (++hopCount >= 512) {
                hopCount = 0;
                detect();
            }
        }
    }

    void detect() {
        const int maxLag = std::clamp((int)(sr / 62.0), 64, (int)diff.size() - 2);
        const int minLag = std::clamp((int)(sr / 1200.0), 8, maxLag - 4);
        const int span = std::min(kBuf, kWin + maxLag + 4);
        const int start = (wp - span + kBuf) & (kBuf - 1);

        double rmsSum = 0.0;
        for (int i = 0; i < span; ++i) {
            float x = ring[(start + i) & (kBuf - 1)];
            work[i] = x;
            if (i < kWin) rmsSum += (double)x * (double)x;
        }
        const float rms = (float)std::sqrt(rmsSum / (double)kWin);
        if (rms < 0.008f) {
            clarity.store(0.0f, std::memory_order_relaxed);
            return;
        }

        // YIN difference function + Cumulative Mean Normalized Difference (CMNDF)
        diff[0] = 1.0f;
        float running = 0.0f;
        for (int tau = 1; tau <= maxLag; ++tau) {
            float d = 0.0f;
            for (int j = 0; j < kWin; ++j) {
                float delta = work[j] - work[j + tau];
                d += delta * delta;
            }
            running += d;
            diff[tau] = (running > 1e-8f) ? (d * (float)tau / running) : 1.0f;
        }

        // Find first local minimum below threshold
        int bestTau = -1;
        constexpr float thr = 0.16f;
        for (int tau = minLag; tau < maxLag; ++tau) {
            if (diff[tau] < thr) {
                while (tau + 1 < maxLag && diff[tau + 1] < diff[tau]) ++tau;
                bestTau = tau;
                break;
            }
        }
        if (bestTau < 0) {
            // Fall back to global min if clear enough
            float minVal = 1.0f;
            for (int tau = minLag; tau < maxLag; ++tau) {
                if (diff[tau] < minVal) { minVal = diff[tau]; bestTau = tau; }
            }
            if (minVal > 0.35f) {
                clarity.store(0.0f, std::memory_order_relaxed);
                return;
            }
        }

        // Parabolic interpolation for sub-cent precision
        float tauEst = (float)bestTau;
        if (bestTau > minLag && bestTau < maxLag - 1) {
            float s0 = diff[bestTau - 1];
            float s1 = diff[bestTau];
            float s2 = diff[bestTau + 1];
            float denom = 2.0f * (2.0f * s1 - s2 - s0);
            if (std::fabs(denom) > 1e-6f) {
                tauEst += std::clamp((s2 - s0) / denom, -0.5f, 0.5f);
            }
        }

        const float f = (float)sr / std::max(1.0f, tauEst);
        const float conf = std::clamp(1.0f - diff[bestTau], 0.0f, 1.0f);
        if (f >= 55.0f && f <= 1250.0f && conf > 0.6f) {
            freqHz.store(f, std::memory_order_relaxed);
            clarity.store(conf, std::memory_order_relaxed);
        }
    }
};

// ============================================================================
// Stereo Phrase Looper (standalone app only; 0 RAM when not prepared)
// States: 0 = Empty, 1 = Recording, 2 = Playing, 3 = Overdubbing, 4 = Stopped
// Actions: 0 = SmartCycle(Rec->Play->Overdub->Play), 1 = Stop, 2 = Clear, 3 = Undo, 4 = Play
// ============================================================================
struct PhraseLooper {
    double sr = 48000.0;
    std::vector<float> bufL, bufR, undoL, undoR;
    int maxFrames = 0;
    int loopLen = 0;
    int undoLen = 0;
    int playPos = 0;
    bool hasUndo = false;
    int state = 0;

    std::atomic<int> pendingAction{-1};
    std::atomic<float> level{0.85f};
    std::atomic<int> pubState{0};
    std::atomic<float> pubProgress{0.0f};
    std::atomic<int> pubLength{0};
    std::mutex exportMtx;

    void prepareStorage(double s, double maxSeconds = 40.0) {
        sr = (s > 1000.0) ? s : 48000.0;
        const int want = std::max(1, (int)(sr * maxSeconds));
        std::lock_guard<std::mutex> lk(exportMtx);
        if (want != maxFrames) {
            maxFrames = want;
            bufL.assign(maxFrames, 0.0f);
            bufR.assign(maxFrames, 0.0f);
            undoL.assign(maxFrames, 0.0f);
            undoR.assign(maxFrames, 0.0f);
        } else {
            std::fill(bufL.begin(), bufL.end(), 0.0f);
            std::fill(bufR.begin(), bufR.end(), 0.0f);
            std::fill(undoL.begin(), undoL.end(), 0.0f);
            std::fill(undoR.begin(), undoR.end(), 0.0f);
        }
        clearInternal();
    }

    void triggerAction(int action) {
        pendingAction.store(action, std::memory_order_release);
    }

    void setLevel(float v) {
        level.store(std::clamp(v, 0.0f, 1.5f), std::memory_order_relaxed);
    }

    int getState() const { return pubState.load(std::memory_order_relaxed); }
    float getProgress() const { return pubProgress.load(std::memory_order_relaxed); }
    int getLength() const { return pubLength.load(std::memory_order_relaxed); }

    int copyAudio(float *outL, float *outR, int maxOut) {
        std::lock_guard<std::mutex> lk(exportMtx);
        int n = std::min(loopLen, maxOut);
        if (n <= 0 || !outL || !outR) return 0;
        std::memcpy(outL, bufL.data(), n * sizeof(float));
        std::memcpy(outR, bufR.data(), n * sizeof(float));
        return n;
    }

    void clearInternal() {
        loopLen = 0;
        undoLen = 0;
        playPos = 0;
        hasUndo = false;
        state = 0;
        pubState.store(0, std::memory_order_relaxed);
        pubProgress.store(0.0f, std::memory_order_relaxed);
        pubLength.store(0, std::memory_order_relaxed);
    }

    void snapshotForUndo() {
        if (loopLen <= 0 || maxFrames <= 0) return;
        std::unique_lock<std::mutex> lk(exportMtx, std::try_to_lock);
        if (!lk.owns_lock()) return;
        std::memcpy(undoL.data(), bufL.data(), loopLen * sizeof(float));
        std::memcpy(undoR.data(), bufR.data(), loopLen * sizeof(float));
        undoLen = loopLen;
        hasUndo = true;
    }

    void applyAction(int act) {
        if (maxFrames <= 0) return;
        if (act == 2) { // Clear
            clearInternal();
            return;
        }
        if (act == 3) { // Undo / Redo toggle
            if (!hasUndo || undoLen <= 0) return;
            std::unique_lock<std::mutex> lk(exportMtx, std::try_to_lock);
            if (!lk.owns_lock()) return;
            bufL.swap(undoL);
            bufR.swap(undoR);
            std::swap(loopLen, undoLen);
            if (playPos >= loopLen) playPos = 0;
            pubLength.store(loopLen, std::memory_order_relaxed);
            return;
        }
        if (act == 1) { // Stop
            if (state == 1 && playPos > 256) {
                loopLen = playPos;
                playPos = 0;
                state = 4;
                pubLength.store(loopLen, std::memory_order_relaxed);
            } else if (state == 2 || state == 3) {
                playPos = 0;
                state = 4;
            }
            pubState.store(state, std::memory_order_relaxed);
            pubProgress.store(0.0f, std::memory_order_relaxed);
            return;
        }
        if (act == 4) { // Play
            if (loopLen > 0) {
                if (playPos >= loopLen) playPos = 0;
                state = 2;
                pubState.store(state, std::memory_order_relaxed);
            }
            return;
        }
        // Smart Cycle (0)
        if (state == 0) {
            playPos = 0;
            loopLen = 0;
            hasUndo = false;
            state = 1; // Recording
        } else if (state == 1) {
            if (playPos > 256) {
                loopLen = playPos;
                // Gentle edge fade to keep loop seam clickless
                const int fade = std::min(128, loopLen / 4);
                for (int i = 0; i < fade; ++i) {
                    float w = (float)i / (float)fade;
                    bufL[i] *= w;
                    bufR[i] *= w;
                    bufL[loopLen - 1 - i] *= w;
                    bufR[loopLen - 1 - i] *= w;
                }
                playPos = 0;
                state = 2; // Playing
                pubLength.store(loopLen, std::memory_order_relaxed);
            } else {
                clearInternal();
            }
        } else if (state == 2) {
            snapshotForUndo();
            state = 3; // Overdubbing
        } else if (state == 3) {
            state = 2; // Back to Playing
        } else if (state == 4 && loopLen > 0) {
            playPos = 0;
            state = 2; // Resume Playing
        }
        pubState.store(state, std::memory_order_relaxed);
    }

    void process(float *L, float *R, int n) {
        if (maxFrames <= 0) return;
        int act = pendingAction.exchange(-1, std::memory_order_acquire);
        if (act >= 0) applyAction(act);
        if (state == 0 || state == 4) return;

        const float lvl = level.load(std::memory_order_relaxed);
        for (int i = 0; i < n; ++i) {
            float inL = L[i], inR = R[i];
            if (state == 1) { // Recording first pass
                if (playPos < maxFrames) {
                    bufL[playPos] = inL;
                    bufR[playPos] = inR;
                    ++playPos;
                } else {
                    // Hit max length -> wrap cleanly to playing
                    loopLen = maxFrames;
                    playPos = 0;
                    state = 2;
                    pubState.store(state, std::memory_order_relaxed);
                    pubLength.store(loopLen, std::memory_order_relaxed);
                }
            } else if (state == 2 && loopLen > 0) { // Playing
                L[i] = inL + bufL[playPos] * lvl;
                R[i] = inR + bufR[playPos] * lvl;
                if (++playPos >= loopLen) playPos = 0;
            } else if (state == 3 && loopLen > 0) { // Overdubbing
                float prevL = bufL[playPos];
                float prevR = bufR[playPos];
                L[i] = inL + prevL * lvl;
                R[i] = inR + prevR * lvl;
                bufL[playPos] = 1.25f * fastTanh((prevL + inL) / 1.25f);
                bufR[playPos] = 1.25f * fastTanh((prevR + inR) / 1.25f);
                if (++playPos >= loopLen) playPos = 0;
            }
        }
        if (state == 1) {
            pubProgress.store((float)playPos / (float)std::max(1, maxFrames), std::memory_order_relaxed);
        } else if (loopLen > 0) {
            pubProgress.store((float)playPos / (float)loopLen, std::memory_order_relaxed);
        }
    }
};

// ============================================================================
// Real-Time Spectral Wiener Denoiser (256-pt STFT, 75% overlap, ~5.3ms latency)
// ============================================================================
class SpectralDenoiser {
public:
    static constexpr int N = 256;
    static constexpr int H = 64;
    static constexpr int HALF = N / 2 + 1; // 129 bins (DC..Nyquist)

    SpectralDenoiser() { initTables(); }

    void prepare(double s) {
        sr = (s > 1000.0) ? s : 48000.0;
        resetBuffers();
    }

    void resetBuffers() {
        for (int c = 0; c < 2; ++c) {
            inRing[c].fill(0.0f);
            outRing[c].fill(0.0f);
            prevCleanPow[c].fill(0.0f);
            prevGain[c].fill(1.0f);
        }
        inPos = 0;
        outPos = 0;
        hopCount = 0;
    }

    // Call from UI thread: seconds > 0 starts timed capture, seconds <= 0 cancels
    void startLearn(float seconds) {
        if (seconds <= 0.0f) {
            cancelTrigger.store(true, std::memory_order_release);
            return;
        }
        int frames = std::max(8, (int)std::lround((seconds * sr) / (double)H));
        learnTarget.store(frames, std::memory_order_relaxed);
        learnTrigger.store(true, std::memory_order_release);
        learnState.store(1, std::memory_order_release);
        learnProgress.store(0.0f, std::memory_order_relaxed);
    }

    void clearProfile() {
        clearTrigger.store(true, std::memory_order_release);
        learnState.store(0, std::memory_order_release);
        learnProgress.store(0.0f, std::memory_order_relaxed);
    }

    int getState() const { return learnState.load(std::memory_order_acquire); }
    float getProgress() const { return learnProgress.load(std::memory_order_relaxed); }

    int getProfile(float *outBins, int maxBins) {
        if (!outBins || maxBins < HALF) return 0;
        std::lock_guard<std::mutex> lk(profileMtx);
        if (!savedHasProfile) return 0;
        std::memcpy(outBins, savedProfile.data(), HALF * sizeof(float));
        return HALF;
    }

    void setProfile(const float *bins, int count) {
        if (!bins || count != HALF) return;
        {
            std::lock_guard<std::mutex> lk(profileMtx);
            std::memcpy(stagingProfile.data(), bins, HALF * sizeof(float));
            std::memcpy(savedProfile.data(), bins, HALF * sizeof(float));
            savedHasProfile = true;
        }
        incomingProfile.store(true, std::memory_order_release);
        learnState.store(2, std::memory_order_release);
        learnProgress.store(1.0f, std::memory_order_relaxed);
    }

    void process(float *L, float *R, int n, float redDb, float sensDb, float smoothPct, float mixPct) {
        if (clearTrigger.exchange(false, std::memory_order_acquire)) {
            noisePow.fill(0.0f);
            hasProfile = false;
            learning = false;
            savePending = false;
            learnState.store(0, std::memory_order_release);
            learnProgress.store(0.0f, std::memory_order_relaxed);
            std::unique_lock<std::mutex> lk(profileMtx, std::try_to_lock);
            if (lk.owns_lock()) savedHasProfile = false;
        }
        if (cancelTrigger.exchange(false, std::memory_order_acquire)) {
            learning = false;
            learnState.store(hasProfile ? 2 : 0, std::memory_order_release);
            learnProgress.store(hasProfile ? 1.0f : 0.0f, std::memory_order_relaxed);
        }
        if (learnTrigger.exchange(false, std::memory_order_acquire)) {
            learnAccum.fill(0.0f);
            learnCount = 0;
            learnGoal = std::max(8, learnTarget.load(std::memory_order_relaxed));
            learning = true;
            learnState.store(1, std::memory_order_release);
            learnProgress.store(0.0f, std::memory_order_relaxed);
        }
        if (incomingProfile.exchange(false, std::memory_order_acquire)) {
            std::unique_lock<std::mutex> lk(profileMtx, std::try_to_lock);
            if (lk.owns_lock()) {
                noisePow = stagingProfile;
                hasProfile = true;
                learning = false;
                learnState.store(2, std::memory_order_release);
                learnProgress.store(1.0f, std::memory_order_relaxed);
            } else {
                incomingProfile.store(true, std::memory_order_release);
            }
        }
        if (savePending) {
            std::unique_lock<std::mutex> lk(profileMtx, std::try_to_lock);
            if (lk.owns_lock()) {
                savedProfile = noisePow;
                savedHasProfile = hasProfile;
                savePending = false;
            }
        }

        const float wet = std::clamp(mixPct * 0.01f, 0.0f, 1.0f);
        const float dry = 1.0f - wet;

        for (int i = 0; i < n; ++i) {
            // Phase-aligned dry sample (exact N-sample delay matching STFT latency)
            const float dryL = inRing[0][inPos];
            const float dryR = inRing[1][inPos];

            inRing[0][inPos] = L[i];
            inRing[1][inPos] = R[i];

            const float wetL = outRing[0][outPos];
            const float wetR = outRing[1][outPos];
            outRing[0][outPos] = 0.0f;
            outRing[1][outPos] = 0.0f;

            inPos = (inPos + 1) & (N - 1);
            outPos = (outPos + 1) & (N - 1);

            if (++hopCount == H) {
                hopCount = 0;
                processFrame(redDb, sensDb, smoothPct);
            }

            L[i] = dryL * dry + wetL * wet;
            R[i] = dryR * dry + wetR * wet;
        }
    }

private:
    double sr = 48000.0;
    std::array<int, N> bitRev{};
    std::array<float, N / 2> twCos{}, twSin{};
    std::array<float, N> win{};

    std::array<std::array<float, N>, 2> inRing{}, outRing{};
    std::array<std::array<float, HALF>, 2> prevCleanPow{}, prevGain{};
    int inPos = 0, outPos = 0, hopCount = 0;

    std::array<float, N> reL{}, imL{}, reR{}, imR{};
    std::array<float, HALF> noisePow{}, learnAccum{}, rawGain{};

    bool hasProfile = false;
    bool learning = false;
    bool savePending = false;
    int learnCount = 0, learnGoal = 1125;

    std::atomic<int> learnTarget{1125};
    std::atomic<int> learnState{0}; // 0: empty, 1: learning, 2: ready
    std::atomic<float> learnProgress{0.0f};
    std::atomic<bool> learnTrigger{false}, cancelTrigger{false}, clearTrigger{false}, incomingProfile{false};

    std::mutex profileMtx;
    std::array<float, HALF> stagingProfile{}, savedProfile{};
    bool savedHasProfile = false;

    void initTables() {
        for (int i = 0; i < N; ++i) {
            int r = 0, v = i;
            for (int b = 0; b < 8; ++b) { r = (r << 1) | (v & 1); v >>= 1; }
            bitRev[i] = r;
            win[i] = std::sqrt(0.5f * (1.0f - std::cos(2.0f * kPi * (float)i / (float)N)));
        }
        for (int i = 0; i < N / 2; ++i) {
            float ang = -2.0f * kPi * (float)i / (float)N;
            twCos[i] = std::cos(ang);
            twSin[i] = std::sin(ang);
        }
        for (int c = 0; c < 2; ++c) prevGain[c].fill(1.0f);
    }

    void fft(float *re, float *im, bool inverse) const {
        for (int i = 0; i < N; ++i) {
            int j = bitRev[i];
            if (i < j) { std::swap(re[i], re[j]); std::swap(im[i], im[j]); }
        }
        const float sign = inverse ? -1.0f : 1.0f;
        for (int len = 2; len <= N; len <<= 1) {
            int half = len >> 1;
            int step = N / len;
            for (int i = 0; i < N; i += len) {
                for (int j = 0; j < half; ++j) {
                    float wr = twCos[j * step];
                    float wi = sign * twSin[j * step];
                    int u = i + j, v = i + j + half;
                    float tr = re[v] * wr - im[v] * wi;
                    float ti = re[v] * wi + im[v] * wr;
                    re[v] = re[u] - tr;
                    im[v] = im[u] - ti;
                    re[u] += tr;
                    im[u] += ti;
                }
            }
        }
        if (inverse) {
            constexpr float invN = 1.0f / (float)N;
            for (int i = 0; i < N; ++i) { re[i] *= invN; im[i] *= invN; }
        }
    }

    void applyWienerChannel(int ch, float *re, float *im, float gFloor, float sensPow, float smooth) {
        const float alphaDD = 0.84f + 0.13f * smooth;
        const float fSm = 0.15f + 0.35f * smooth;
        const float atk = 0.60f; // Fast attack preserves guitar pick transients
        const float rel = 0.15f + 0.78f * smooth;

        for (int k = 0; k < HALF; ++k) {
            const float sigPow = re[k] * re[k] + im[k] * im[k];
            const float nEst = std::max(noisePow[k] * sensPow, 1e-12f);
            const float gamma = sigPow / nEst;
            const float xi = alphaDD * (prevCleanPow[ch][k] / nEst) + (1.0f - alphaDD) * std::max(gamma - 1.0f, 0.0f);
            const float gW = xi / (1.0f + xi);
            rawGain[k] = std::clamp(gW, gFloor, 1.0f);
        }

        for (int k = 0; k < HALF; ++k) {
            float gTarget = rawGain[k];
            if (k > 0 && k < HALF - 1) {
                gTarget = (1.0f - fSm) * rawGain[k] + 0.5f * fSm * (rawGain[k - 1] + rawGain[k + 1]);
            }
            float g = prevGain[ch][k];
            g = (gTarget > g) ? (g + atk * (gTarget - g)) : (rel * g + (1.0f - rel) * gTarget);
            prevGain[ch][k] = g;

            const float sigPow = re[k] * re[k] + im[k] * im[k];
            prevCleanPow[ch][k] = (g * g) * sigPow;

            re[k] *= g;
            im[k] *= g;
            if (k > 0 && k < N / 2) {
                re[N - k] *= g;
                im[N - k] *= g;
            }
        }
    }

    void processFrame(float redDb, float sensDb, float smoothPct) {
        for (int k = 0; k < N; ++k) {
            const int idx = (inPos + k) & (N - 1);
            const float w = win[k];
            reL[k] = inRing[0][idx] * w; imL[k] = 0.0f;
            reR[k] = inRing[1][idx] * w; imR[k] = 0.0f;
        }

        fft(reL.data(), imL.data(), false);
        fft(reR.data(), imR.data(), false);

        if (learning) {
            for (int k = 0; k < HALF; ++k) {
                const float pL = reL[k] * reL[k] + imL[k] * imL[k];
                const float pR = reR[k] * reR[k] + imR[k] * imR[k];
                learnAccum[k] += 0.5f * (pL + pR);
            }
            ++learnCount;
            learnProgress.store(std::min(1.0f, (float)learnCount / (float)learnGoal), std::memory_order_relaxed);
            if (learnCount >= learnGoal) {
                const float inv = 1.0f / (float)learnCount;
                for (int k = 0; k < HALF; ++k) noisePow[k] = learnAccum[k] * inv;
                hasProfile = true;
                learning = false;
                savePending = true;
                learnState.store(2, std::memory_order_release);
                learnProgress.store(1.0f, std::memory_order_relaxed);
            }
        } else if (hasProfile && redDb > 0.1f) {
            const float gFloor = dbToLin(-std::clamp(redDb, 0.0f, 48.0f));
            const float sensLin = dbToLin(std::clamp(sensDb, -18.0f, 24.0f));
            const float sensPow = sensLin * sensLin;
            const float smooth = std::clamp(smoothPct * 0.01f, 0.0f, 1.0f);
            applyWienerChannel(0, reL.data(), imL.data(), gFloor, sensPow, smooth);
            applyWienerChannel(1, reR.data(), imR.data(), gFloor, sensPow, smooth);
        }

        fft(reL.data(), imL.data(), true);
        fft(reR.data(), imR.data(), true);

        for (int k = 0; k < N; ++k) {
            const int idx = (outPos + k) & (N - 1);
            const float w = win[k] * 0.5f; // Root-Hann^2 * 0.5 = exact unity COLA at 75% overlap
            outRing[0][idx] += reL[k] * w;
            outRing[1][idx] += reR[k] * w;
        }
    }
};

} // namespace tv