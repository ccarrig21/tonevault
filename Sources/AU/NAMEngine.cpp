#include "NAMEngine.h"
#include "EffectsDSP.hpp"
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <vector>
#include "NAM/dsp.h"
#if __has_include("NAM/get_dsp.h")
#include "NAM/get_dsp.h"
#endif

namespace {

static constexpr int kEnableParam[TVBlockCount] = {
    TVParamGateOn, TVParamCompOn, TVParamDriveOn, TVParamAmpOn,
    TVParamCabOn, TVParamModOn, TVParamDelayOn, TVParamReverbOn,
    TVParamDenoiseOn, TVParamEQOn, TVParamOctOn, TVParamWahOn, TVParamLoFiOn
};

inline uint64_t packOrder(const int *order) {
    uint64_t v = 0;
    for (int i = 0; i < TVBlockCount; ++i) {
        v |= (uint64_t)(order[i] & 0xF) << (i * 4);
    }
    return v;
}

struct Engine {
    std::mutex ampMtx;
    std::unique_ptr<nam::DSP> dsp;

    std::mutex irMtx;
    std::unique_ptr<tv::IRConvolver> ir;

    std::mutex irBMtx;
    std::unique_ptr<tv::IRConvolver> irB;

    double sr = 48000.0;
    int maxFrames = 1024;

    std::vector<NAM_SAMPLE> namIn, namOut;
    std::vector<float> bufL, bufR, dryL, dryR;

    std::atomic<float> p[TVParamCount];
    std::atomic<bool> eqDirty{true};
    std::atomic<bool> cabDirty{true};
    // Default order: Denoise(8), Gate(0), Comp(1), Oct(10), Wah(11), Drive(2), Amp(3), Cab(4), EQ(9), Mod(5), LoFi(12), Delay(6), Reverb(7)
    std::atomic<uint64_t> chainOrder{0x76C59432BA108ULL};

    // DSP units
    tv::Biquad eqLo, eqMid, eqHi;
    tv::Biquad cabHP, cabLP;
    tv::Biquad cabHPR, cabLPR;
    float gateEnv = 0.0f, gateGain = 1.0f;
    tv::SpectralDenoiser denoise;
    bool denoiseWasActive = false;
    tv::Compressor comp;
    tv::Overdrive drive;
    tv::Modulation mod;
    tv::StereoDelay delay;
    tv::FDNReverb reverb;
    tv::GraphicEQ7 geq;
    tv::OctaveShifter oct;
    tv::AutoWah wah;
    tv::LoFiTape lofi;
    tv::StereoWidener stereo;
    tv::ChromaticTuner tuner;
    tv::PhraseLooper looper;

    // Clickless stop/start fade & tail reset
    std::atomic<bool> resetRequested{false};
    std::atomic<float> fadeTarget{1.0f};
    float outFade = 1.0f;

    // Clickless per-block bypass smoothing
    std::array<float, TVBlockCount> blkSmooth{1, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0};

    Engine() {
        const float defs[TVParamCount] = {
            0, -70, 0, 0, 0, 0,                    // 0..5 core
            1, 0, 0, 1, 1, 0, 0, 0,                // 6..13 enables
            60,                                    // 14 gate rel
            -22, 4, 10, 120, 3, 100,               // 15..20 comp
            45, 55, 0, 0,                          // 21..24 drive
            80, 9500, 0,                           // 25..27 cab
            0, 1.2f, 50, 45,                       // 28..31 mod
            1, 360, 38, 4200, 28,                  // 32..36 delay
            1, 2.2f, 20, 6500, 25,                 // 37..41 reverb
            0, 24, 3, 45, 100,                     // 42..46 denoise
            0, 0, 0, 0,                            // 47..50 new enables
            0, 0, 0, 0, 0, 0, 0, 0,                // 51..58 7-band EQ + level
            0, 100, 50, 5500,                      // 59..62 octave
            0, 55, 65, 70, 80,                     // 63..67 auto-wah
            25, 0, 35, 5200, 60,                   // 68..72 lo-fi tape
            1, 100,                                // 73..74 stereo mode & width
            0, 0, 0,                               // 75..77 dual-IR blend, dry, spread
            120, 0                                 // 78..79 tempo BPM & delay sync
        };
        for (int i = 0; i < TVParamCount; ++i) p[i].store(defs[i], std::memory_order_relaxed);
    }
};

void updateEQ(Engine *e) {
    e->eqLo.set(0, e->sr, 100.0, e->p[TVParamBass].load(std::memory_order_relaxed), 0.7);
    e->eqMid.set(1, e->sr, 700.0, e->p[TVParamMid].load(std::memory_order_relaxed), 0.7);
    e->eqHi.set(2, e->sr, 3500.0, e->p[TVParamTreble].load(std::memory_order_relaxed), 0.7);
}

void updateCabFilters(Engine *e) {
    const double lo = e->p[TVParamCabLoCut].load(std::memory_order_relaxed);
    const double hi = e->p[TVParamCabHiCut].load(std::memory_order_relaxed);
    e->cabHP.set(4, e->sr, lo, 0.0, 0.707);
    e->cabLP.set(3, e->sr, hi, 0.0, 0.707);
    e->cabHPR.set(4, e->sr, lo, 0.0, 0.707);
    e->cabLPR.set(3, e->sr, hi, 0.0, 0.707);
}

void processGate(Engine *e, float *L, float *R, int n) {
    const float gateDb = e->p[TVParamGateThr].load(std::memory_order_relaxed);
    if (gateDb <= -89.0f) return;
    const float thr = tv::dbToLin(gateDb);
    const float relMs = std::clamp(e->p[TVParamGateRel].load(std::memory_order_relaxed), 10.0f, 300.0f);
    const float rel = std::exp(-1.0f / (relMs * 0.001f * (float)e->sr));
    const float sm = 1.0f - std::exp(-1.0f / (0.004f * (float)e->sr));

    for (int i = 0; i < n; ++i) {
        float a = std::max(std::fabs(L[i]), std::fabs(R[i]));
        e->gateEnv = (a > e->gateEnv) ? a : (e->gateEnv * rel);
        float target = (e->gateEnv > thr) ? 1.0f : 0.0f;
        e->gateGain += (target - e->gateGain) * sm;
        L[i] *= e->gateGain;
        R[i] *= e->gateGain;
    }
}

void processAmp(Engine *e, float *L, float *R, int n) {
    for (int i = 0; i < n; ++i) e->namIn[i] = (NAM_SAMPLE)(0.5f * (L[i] + R[i]));
    {
        std::unique_lock<std::mutex> lk(e->ampMtx, std::try_to_lock);
        NAM_SAMPLE *inCh[1] = {e->namIn.data()};
        NAM_SAMPLE *outCh[1] = {e->namOut.data()};
        if (lk.owns_lock() && e->dsp) {
            e->dsp->process(inCh, outCh, n);
        } else {
            std::copy(e->namIn.begin(), e->namIn.begin() + n, e->namOut.begin());
        }
    }
    for (int i = 0; i < n; ++i) {
        float y = (float)e->namOut[i];
        y = e->eqHi.run(e->eqMid.run(e->eqLo.run(y)));
        L[i] = y;
        R[i] = y;
    }
}

void processCab(Engine *e, float *L, float *R, int n) {
    const float lvl = tv::dbToLin(e->p[TVParamCabLevel].load(std::memory_order_relaxed));
    const float blend = std::clamp(e->p[TVParamCabBlend].load(std::memory_order_relaxed) * 0.01f, 0.0f, 1.0f);
    const float dryMix = std::clamp(e->p[TVParamCabDry].load(std::memory_order_relaxed) * 0.01f, 0.0f, 1.0f);
    const float spread = std::clamp(e->p[TVParamCabSpread].load(std::memory_order_relaxed) * 0.01f, 0.0f, 1.0f);

    std::unique_lock<std::mutex> lkA(e->irMtx, std::try_to_lock);
    std::unique_lock<std::mutex> lkB(e->irBMtx, std::try_to_lock);
    const bool hasA = lkA.owns_lock() && e->ir != nullptr;
    const bool hasB = lkB.owns_lock() && e->irB != nullptr;
    const bool dual = hasA && hasB;

    // Equal-power crossfade between Slot A and Slot B
    const float ang = blend * (tv::kPi * 0.5f);
    const float gA = std::cos(ang);
    const float gB = std::sin(ang);
    // Stereo spread pans A -> L and B -> R with gentle centered makeup
    const float comp = 1.0f + spread * (std::min(gA, gB) * 0.5857864f);
    const float gAL = std::min(1.0f, gA * comp);
    const float gBR = std::min(1.0f, gB * comp);
    const float gAR = gA * (1.0f - spread);
    const float gBL = gB * (1.0f - spread);

    for (int i = 0; i < n; ++i) {
        const float inL = L[i];
        const float inR = R[i];
        const float mono = 0.5f * (inL + inR);

        float wL = mono, wR = mono;
        if (dual) {
            const float a = e->ir->processSample(mono);
            const float b = e->irB->processSample(mono);
            wL = a * gAL + b * gBL;
            wR = a * gAR + b * gBR;
        } else if (hasA) {
            const float a = e->ir->processSample(mono);
            wL = a;
            wR = a;
        } else if (hasB) {
            const float b = e->irB->processSample(mono);
            wL = b;
            wR = b;
        }

        wL = e->cabLP.run(e->cabHP.run(wL));
        wR = e->cabLPR.run(e->cabHPR.run(wR));

        L[i] = (inL * dryMix + wL * (1.0f - dryMix)) * lvl;
        R[i] = (inR * dryMix + wR * (1.0f - dryMix)) * lvl;
    }
}

} // namespace

extern "C" {

NAMEngineRef NAMEngineCreate(void) {
    static std::once_flag once;
    std::call_once(once, [] { nam::activations::Activation::enable_fast_tanh(); });
    return new Engine();
}

void NAMEngineDestroy(NAMEngineRef r) {
    delete static_cast<Engine *>(r);
}

void NAMEnginePrepare(NAMEngineRef r, double sr, int maxFrames) {
    auto *e = static_cast<Engine *>(r);
    e->sr = (sr > 1000.0) ? sr : 48000.0;
    e->maxFrames = std::max(1, maxFrames);

    e->namIn.assign(e->maxFrames, 0);
    e->namOut.assign(e->maxFrames, 0);
    e->bufL.assign(e->maxFrames, 0.0f);
    e->bufR.assign(e->maxFrames, 0.0f);
    e->dryL.assign(e->maxFrames, 0.0f);
    e->dryR.assign(e->maxFrames, 0.0f);

    e->eqLo.reset(); e->eqMid.reset(); e->eqHi.reset();
    e->cabHP.reset(); e->cabLP.reset();
    e->cabHPR.reset(); e->cabLPR.reset();
    e->gateEnv = 0.0f; e->gateGain = 1.0f;

    e->denoise.prepare(e->sr);
    e->denoiseWasActive = false;
    e->comp.prepare(e->sr);
    e->drive.prepare(e->sr);
    e->mod.prepare(e->sr);
    e->delay.prepare(e->sr);
    e->reverb.prepare(e->sr);
    e->geq.prepare(e->sr);
    e->oct.prepare(e->sr);
    e->wah.prepare(e->sr);
    e->lofi.prepare(e->sr);
    e->stereo.prepare(e->sr);
    e->tuner.prepare(e->sr);
    e->looper.sr = e->sr;
    e->resetRequested.store(false, std::memory_order_relaxed);
    e->fadeTarget.store(1.0f, std::memory_order_relaxed);
    e->outFade = 0.0f; // Fade in smoothly over ~20ms on start

    e->eqDirty = true;
    e->cabDirty = true;

    {
        std::lock_guard<std::mutex> g(e->ampMtx);
        if (e->dsp) e->dsp->Reset(e->sr, e->maxFrames);
    }
    {
        std::lock_guard<std::mutex> g(e->irMtx);
        if (e->ir) e->ir->reset();
    }
    {
        std::lock_guard<std::mutex> g(e->irBMtx);
        if (e->irB) e->irB->reset();
    }
}

void NAMEngineReset(NAMEngineRef r) {
    auto *e = static_cast<Engine *>(r);
    e->resetRequested.store(true, std::memory_order_release);
}

void NAMEngineSetOutputFade(NAMEngineRef r, bool muted) {
    auto *e = static_cast<Engine *>(r);
    e->fadeTarget.store(muted ? 0.0f : 1.0f, std::memory_order_release);
}

bool NAMEngineLoadModel(NAMEngineRef r, const char *path) {
    auto *e = static_cast<Engine *>(r);
    if (!path || path[0] == '\0') {
        std::unique_ptr<nam::DSP> empty;
        std::lock_guard<std::mutex> g(e->ampMtx);
        std::swap(e->dsp, empty);
        return true;
    }
    try {
        std::unique_ptr<nam::DSP> d = nam::get_dsp(std::filesystem::path(path));
        if (!d) return false;
        d->Reset(e->sr, e->maxFrames);
        std::lock_guard<std::mutex> g(e->ampMtx);
        std::swap(e->dsp, d);
        return true;
    } catch (...) {
        return false;
    }
}

bool NAMEngineLoadIR(NAMEngineRef r, const float *samples, int count) {
    auto *e = static_cast<Engine *>(r);
    if (!samples || count <= 0) {
        std::unique_ptr<tv::IRConvolver> empty;
        std::lock_guard<std::mutex> g(e->irMtx);
        std::swap(e->ir, empty);
        return true;
    }
    try {
        auto conv = std::make_unique<tv::IRConvolver>();
        conv->load(samples, count);
        std::lock_guard<std::mutex> g(e->irMtx);
        std::swap(e->ir, conv);
        return true;
    } catch (...) {
        return false;
    }
}

bool NAMEngineLoadIRB(NAMEngineRef r, const float *samples, int count) {
    auto *e = static_cast<Engine *>(r);
    if (!samples || count <= 0) {
        std::unique_ptr<tv::IRConvolver> empty;
        std::lock_guard<std::mutex> g(e->irBMtx);
        std::swap(e->irB, empty);
        return true;
    }
    try {
        auto conv = std::make_unique<tv::IRConvolver>();
        conv->load(samples, count);
        std::lock_guard<std::mutex> g(e->irBMtx);
        std::swap(e->irB, conv);
        return true;
    } catch (...) {
        return false;
    }
}

void NAMEngineSetParam(NAMEngineRef r, int id, float v) {
    auto *e = static_cast<Engine *>(r);
    if (id < 0 || id >= TVParamCount) return;
    e->p[id].store(v, std::memory_order_relaxed);
    if (id >= TVParamBass && id <= TVParamTreble) e->eqDirty = true;
    if (id == TVParamCabLoCut || id == TVParamCabHiCut) e->cabDirty = true;
}

void NAMEngineSetChainOrder(NAMEngineRef r, const int *order, int count) {
    auto *e = static_cast<Engine *>(r);
    if (!order || count != TVBlockCount) return;
    bool seen[TVBlockCount] = {};
    for (int i = 0; i < TVBlockCount; ++i) {
        if (order[i] < 0 || order[i] >= TVBlockCount || seen[order[i]]) return;
        seen[order[i]] = true;
    }
    e->chainOrder.store(packOrder(order), std::memory_order_relaxed);
}

void NAMEngineStartNoiseLearn(NAMEngineRef r, float seconds) {
    static_cast<Engine *>(r)->denoise.startLearn(seconds);
}

void NAMEngineClearNoiseProfile(NAMEngineRef r) {
    static_cast<Engine *>(r)->denoise.clearProfile();
}

int NAMEngineGetNoiseLearnState(NAMEngineRef r) {
    return static_cast<Engine *>(r)->denoise.getState();
}

float NAMEngineGetNoiseLearnProgress(NAMEngineRef r) {
    return static_cast<Engine *>(r)->denoise.getProgress();
}

int NAMEngineGetNoiseProfile(NAMEngineRef r, float *outBins, int maxBins) {
    return static_cast<Engine *>(r)->denoise.getProfile(outBins, maxBins);
}

void NAMEngineSetNoiseProfile(NAMEngineRef r, const float *bins, int count) {
    static_cast<Engine *>(r)->denoise.setProfile(bins, count);
}

void NAMEngineSetTunerEnabled(NAMEngineRef r, bool enabled, bool mute) {
    static_cast<Engine *>(r)->tuner.setEnabled(enabled, mute);
}

void NAMEngineGetTunerState(NAMEngineRef r, float *outFreqHz, float *outClarity) {
    auto *e = static_cast<Engine *>(r);
    if (outFreqHz) *outFreqHz = e->tuner.freqHz.load(std::memory_order_relaxed);
    if (outClarity) *outClarity = e->tuner.clarity.load(std::memory_order_relaxed);
}

void NAMEngineEnableLooper(NAMEngineRef r, double maxSeconds) {
    auto *e = static_cast<Engine *>(r);
    if (e->looper.maxFrames <= 0) {
        e->looper.prepareStorage(e->sr, maxSeconds);
    } else {
        e->looper.sr = e->sr;
    }
}

void NAMEngineLooperAction(NAMEngineRef r, int action) {
    static_cast<Engine *>(r)->looper.triggerAction(action);
}

void NAMEngineLooperSetLevel(NAMEngineRef r, float level) {
    static_cast<Engine *>(r)->looper.setLevel(level);
}

int NAMEngineGetLooperState(NAMEngineRef r) {
    return static_cast<Engine *>(r)->looper.getState();
}

float NAMEngineGetLooperProgress(NAMEngineRef r) {
    return static_cast<Engine *>(r)->looper.getProgress();
}

int NAMEngineGetLooperLength(NAMEngineRef r) {
    return static_cast<Engine *>(r)->looper.getLength();
}

int NAMEngineCopyLooperAudio(NAMEngineRef r, float *outL, float *outR, int maxFrames) {
    return static_cast<Engine *>(r)->looper.copyAudio(outL, outR, maxFrames);
}

void NAMEngineProcess(NAMEngineRef r, const float *in, float *oL, float *oR, int n) {
    NAMEngineProcessStereo(r, in, in, oL, oR, n);
}

void NAMEngineProcessStereo(NAMEngineRef r, const float *inL, const float *inR, float *oL, float *oR, int n) {
    auto *e = static_cast<Engine *>(r);
    if (n <= 0) return;
    if (n > e->maxFrames) {
        for (int off = 0; off < n; off += e->maxFrames) {
            int c = std::min(n - off, e->maxFrames);
            NAMEngineProcessStereo(r, inL + off, inR + off, oL + off, oR + off, c);
        }
        return;
    }

    if (e->resetRequested.exchange(false, std::memory_order_acquire)) {
        e->eqLo.reset(); e->eqMid.reset(); e->eqHi.reset();
        e->cabHP.reset(); e->cabLP.reset();
        e->cabHPR.reset(); e->cabLPR.reset();
        e->tuner.reset();
        e->gateEnv = 0.0f; e->gateGain = 1.0f;
        e->denoise.resetBuffers();
        e->denoiseWasActive = false;
        e->comp.envDb = -90.0f;
        for (int c = 0; c < 2; ++c) {
            e->drive.preHP[c].reset(); e->drive.midBump[c].reset();
            e->drive.toneLP[c].reset(); e->drive.aaLP[c].reset();
            e->drive.prevIn[c] = 0.0f;
            e->drive.lastTone = -1.0f;
            e->drive.lastMode = -1;
        }
        std::fill(e->mod.bufL.begin(), e->mod.bufL.end(), 0.0f);
        std::fill(e->mod.bufR.begin(), e->mod.bufR.end(), 0.0f);
        e->mod.writePos = 0; e->mod.phase = 0.0f;
        std::memset(e->mod.apState, 0, sizeof(e->mod.apState));
        e->mod.phaserFb[0] = e->mod.phaserFb[1] = 0.0f;
        std::fill(e->delay.bufL.begin(), e->delay.bufL.end(), 0.0f);
        std::fill(e->delay.bufR.begin(), e->delay.bufR.end(), 0.0f);
        e->delay.writePos = 0; e->delay.wowPhase = 0.0f;
        e->delay.lpL.reset(); e->delay.lpR.reset();
        e->delay.hpL.reset(); e->delay.hpR.reset();
        e->reverb.reset();
        for (int c = 0; c < 2; ++c) {
            for (int b = 0; b < tv::GraphicEQ7::kBands; ++b) e->geq.filt[c][b].reset();
            e->oct.subTap[c].reset(); e->oct.upTap[c].reset(); e->oct.toneLP[c].reset();
            e->wah.ic1eq[c] = e->wah.ic2eq[c] = 0.0f;
            e->lofi.lp[c].reset(); e->lofi.hp[c].reset();
        }
        e->wah.env = 0.0f; e->wah.lfoPhase = 0.0f;
        std::fill(e->lofi.bufL.begin(), e->lofi.bufL.end(), 0.0f);
        std::fill(e->lofi.bufR.begin(), e->lofi.bufR.end(), 0.0f);
        e->lofi.wp = 0; e->lofi.p1 = e->lofi.p2 = 0.0f;
        e->lofi.holdCnt = 0.0f; e->lofi.holdL = e->lofi.holdR = 0.0f;
        e->stereo.reset();
        e->eqDirty = true;
        e->cabDirty = true;
    }

    if (e->eqDirty.exchange(false)) updateEQ(e);
    if (e->cabDirty.exchange(false)) updateCabFilters(e);

    const float inG = tv::dbToLin(e->p[TVParamInput].load(std::memory_order_relaxed));
    const float outG = tv::dbToLin(e->p[TVParamOutput].load(std::memory_order_relaxed));

    // Feed raw guitar input directly to tuner (pre-gate, pre-FX)
    e->tuner.push(inL, inR, n);

    float *L = e->bufL.data();
    float *R = e->bufR.data();
    for (int i = 0; i < n; ++i) {
        L[i] = inL[i] * inG;
        R[i] = inR[i] * inG;
    }

    const uint64_t packed = e->chainOrder.load(std::memory_order_relaxed);
    const float rampStep = 1.0f / std::max(1.0f, 0.005f * (float)e->sr);

    for (int slot = 0; slot < TVBlockCount; ++slot) {
        const int blk = (int)((packed >> (slot * 4)) & 0xF);
        if (blk < 0 || blk >= TVBlockCount) continue;

        const bool active = e->p[kEnableParam[blk]].load(std::memory_order_relaxed) >= 0.5f;
        const float curMix = e->blkSmooth[blk];

        if (!active && curMix <= 0.0001f) {
            e->blkSmooth[blk] = 0.0f;
            if (blk == TVBlockDenoise && e->denoiseWasActive) {
                e->denoise.resetBuffers();
                e->denoiseWasActive = false;
            }
            continue;
        }

        const bool ramping = (active && curMix < 0.9999f) || (!active && curMix > 0.0001f);
        if (ramping) {
            std::memcpy(e->dryL.data(), L, n * sizeof(float));
            std::memcpy(e->dryR.data(), R, n * sizeof(float));
        }

        switch (blk) {
            case TVBlockDenoise:
                e->denoiseWasActive = true;
                e->denoise.process(L, R, n,
                    e->p[TVParamDenoiseRed].load(std::memory_order_relaxed),
                    e->p[TVParamDenoiseSens].load(std::memory_order_relaxed),
                    e->p[TVParamDenoiseSmooth].load(std::memory_order_relaxed),
                    e->p[TVParamDenoiseMix].load(std::memory_order_relaxed));
                break;
            case TVBlockGate:
                processGate(e, L, R, n);
                break;
            case TVBlockComp:
                e->comp.process(L, R, n,
                    e->p[TVParamCompThr].load(std::memory_order_relaxed),
                    e->p[TVParamCompRatio].load(std::memory_order_relaxed),
                    e->p[TVParamCompAtk].load(std::memory_order_relaxed),
                    e->p[TVParamCompRel].load(std::memory_order_relaxed),
                    e->p[TVParamCompGain].load(std::memory_order_relaxed),
                    e->p[TVParamCompMix].load(std::memory_order_relaxed));
                break;
            case TVBlockDrive:
                e->drive.process(L, R, n,
                    e->p[TVParamDrive].load(std::memory_order_relaxed),
                    e->p[TVParamDriveTone].load(std::memory_order_relaxed),
                    e->p[TVParamDriveLvl].load(std::memory_order_relaxed),
                    (int)std::lround(e->p[TVParamDriveMode].load(std::memory_order_relaxed)));
                break;
            case TVBlockAmp:
                processAmp(e, L, R, n);
                break;
            case TVBlockCab:
                processCab(e, L, R, n);
                break;
            case TVBlockMod:
                e->mod.process(L, R, n,
                    (int)std::lround(e->p[TVParamModMode].load(std::memory_order_relaxed)),
                    e->p[TVParamModRate].load(std::memory_order_relaxed),
                    e->p[TVParamModDepth].load(std::memory_order_relaxed),
                    e->p[TVParamModMix].load(std::memory_order_relaxed));
                break;
            case TVBlockDelay: {
                float delayMs = e->p[TVParamDelayTime].load(std::memory_order_relaxed);
                const int syncDiv = (int)std::lround(e->p[TVParamDelaySync].load(std::memory_order_relaxed));
                if (syncDiv > 0) {
                    static constexpr float kMult[6] = { 0.0f, 2.0f, 1.0f, 0.75f, 0.5f, 0.25f };
                    const float bpm = std::clamp(e->p[TVParamTempoBPM].load(std::memory_order_relaxed), 40.0f, 240.0f);
                    const int idx = std::clamp(syncDiv, 1, 5);
                    delayMs = std::clamp((60000.0f / bpm) * kMult[idx], 20.0f, 1200.0f);
                }
                e->delay.process(L, R, n,
                    (int)std::lround(e->p[TVParamDelayMode].load(std::memory_order_relaxed)),
                    delayMs,
                    e->p[TVParamDelayFdbk].load(std::memory_order_relaxed),
                    e->p[TVParamDelayTone].load(std::memory_order_relaxed),
                    e->p[TVParamDelayMix].load(std::memory_order_relaxed));
                break;
            }
            case TVBlockReverb:
                e->reverb.process(L, R, n,
                    (int)std::lround(e->p[TVParamRevMode].load(std::memory_order_relaxed)),
                    e->p[TVParamRevDecay].load(std::memory_order_relaxed),
                    e->p[TVParamRevPreDly].load(std::memory_order_relaxed),
                    e->p[TVParamRevDamp].load(std::memory_order_relaxed),
                    e->p[TVParamRevMix].load(std::memory_order_relaxed));
                break;
            case TVBlockEQ: {
                float gains[tv::GraphicEQ7::kBands] = {
                    e->p[TVParamEQ100].load(std::memory_order_relaxed),
                    e->p[TVParamEQ200].load(std::memory_order_relaxed),
                    e->p[TVParamEQ400].load(std::memory_order_relaxed),
                    e->p[TVParamEQ800].load(std::memory_order_relaxed),
                    e->p[TVParamEQ1k6].load(std::memory_order_relaxed),
                    e->p[TVParamEQ3k2].load(std::memory_order_relaxed),
                    e->p[TVParamEQ6k4].load(std::memory_order_relaxed)
                };
                e->geq.process(L, R, n, gains,
                    e->p[TVParamEQLvl].load(std::memory_order_relaxed));
                break;
            }
            case TVBlockOct:
                e->oct.process(L, R, n,
                    (int)std::lround(e->p[TVParamOctMode].load(std::memory_order_relaxed)),
                    e->p[TVParamOctDry].load(std::memory_order_relaxed),
                    e->p[TVParamOctMix].load(std::memory_order_relaxed),
                    e->p[TVParamOctTone].load(std::memory_order_relaxed));
                break;
            case TVBlockWah:
                e->wah.process(L, R, n,
                    (int)std::lround(e->p[TVParamWahMode].load(std::memory_order_relaxed)),
                    e->p[TVParamWahSens].load(std::memory_order_relaxed),
                    e->p[TVParamWahReso].load(std::memory_order_relaxed),
                    e->p[TVParamWahRange].load(std::memory_order_relaxed),
                    e->p[TVParamWahMix].load(std::memory_order_relaxed));
                break;
            case TVBlockLoFi:
                e->lofi.process(L, R, n,
                    e->p[TVParamLoFiDrive].load(std::memory_order_relaxed),
                    e->p[TVParamLoFiCrush].load(std::memory_order_relaxed),
                    e->p[TVParamLoFiWobble].load(std::memory_order_relaxed),
                    e->p[TVParamLoFiTone].load(std::memory_order_relaxed),
                    e->p[TVParamLoFiMix].load(std::memory_order_relaxed));
                break;
        }

        if (ramping) {
            float m = curMix;
            const float target = active ? 1.0f : 0.0f;
            for (int i = 0; i < n; ++i) {
                if (m < target) m = std::min(target, m + rampStep);
                else if (m > target) m = std::max(target, m - rampStep);
                L[i] = e->dryL[i] * (1.0f - m) + L[i] * m;
                R[i] = e->dryR[i] * (1.0f - m) + R[i] * m;
            }
            e->blkSmooth[blk] = m;
        } else {
            e->blkSmooth[blk] = active ? 1.0f : 0.0f;
        }
    }

    const int stereoMode = (int)std::lround(e->p[TVParamStereoMode].load(std::memory_order_relaxed));
    const float stereoWidth = e->p[TVParamStereoWidth].load(std::memory_order_relaxed);
    e->stereo.process(L, R, n, stereoMode, stereoWidth);

    // Stereo phrase looper (zero-cost no-op in AUv3 extension)
    e->looper.process(L, R, n);

    const bool tunerMute = e->tuner.mute.load(std::memory_order_relaxed);
    const float fadeGoal = (e->fadeTarget.load(std::memory_order_relaxed) < 0.5f || tunerMute) ? 0.0f : 1.0f;
    const float fadeStep = 1.0f / std::max(1.0f, 0.020f * (float)e->sr);
    float fade = e->outFade;

    for (int i = 0; i < n; ++i) {
        if (fade < fadeGoal) fade = std::min(fadeGoal, fade + fadeStep);
        else if (fade > fadeGoal) fade = std::max(fadeGoal, fade - fadeStep);

        float yL = L[i] * outG * fade;
        float yR = R[i] * outG * fade;
        // Transparent safety limiter above +-0.85 prevents digital pops/clips on extreme peaks
        auto limit = [](float v) -> float {
            if (!std::isfinite(v)) return 0.0f;
            const float a = std::fabs(v);
            if (a <= 0.85f) return v;
            const float s = (v < 0.0f) ? -1.0f : 1.0f;
            return s * (0.85f + 0.14f * tv::fastTanh((a - 0.85f) / 0.35f));
        };
        oL[i] = limit(yL);
        oR[i] = limit(yR);
    }
    e->outFade = fade;
}

} // extern "C"