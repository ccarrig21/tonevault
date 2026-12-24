#pragma once
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef void *NAMEngineRef;

enum {
    /* Legacy core params (addresses 0..5 preserved for session compatibility) */
    TVParamInput = 0,
    TVParamGateThr = 1,
    TVParamBass = 2,
    TVParamMid = 3,
    TVParamTreble = 4,
    TVParamOutput = 5,

    /* Block enable flags (0 = bypassed, 1 = active) */
    TVParamGateOn = 6,
    TVParamCompOn = 7,
    TVParamDriveOn = 8,
    TVParamAmpOn = 9,
    TVParamCabOn = 10,
    TVParamModOn = 11,
    TVParamDelayOn = 12,
    TVParamReverbOn = 13,

    /* Gate extra */
    TVParamGateRel = 14,

    /* Compressor */
    TVParamCompThr = 15,
    TVParamCompRatio = 16,
    TVParamCompAtk = 17,
    TVParamCompRel = 18,
    TVParamCompGain = 19,
    TVParamCompMix = 20,

    /* Overdrive */
    TVParamDrive = 21,
    TVParamDriveTone = 22,
    TVParamDriveLvl = 23,
    TVParamDriveMode = 24,

    /* Cab IR */
    TVParamCabLoCut = 25,
    TVParamCabHiCut = 26,
    TVParamCabLevel = 27,

    /* Modulation */
    TVParamModMode = 28,
    TVParamModRate = 29,
    TVParamModDepth = 30,
    TVParamModMix = 31,

    /* Delay */
    TVParamDelayMode = 32,
    TVParamDelayTime = 33,
    TVParamDelayFdbk = 34,
    TVParamDelayTone = 35,
    TVParamDelayMix = 36,

    /* Reverb */
    TVParamRevMode = 37,
    TVParamRevDecay = 38,
    TVParamRevPreDly = 39,
    TVParamRevDamp = 40,
    TVParamRevMix = 41,

    /* Spectral Denoiser */
    TVParamDenoiseOn = 42,
    TVParamDenoiseRed = 43,
    TVParamDenoiseSens = 44,
    TVParamDenoiseSmooth = 45,
    TVParamDenoiseMix = 46,

    /* New block enables */
    TVParamEQOn = 47,
    TVParamOctOn = 48,
    TVParamWahOn = 49,
    TVParamLoFiOn = 50,

    /* 7-Band Graphic EQ */
    TVParamEQ100 = 51,
    TVParamEQ200 = 52,
    TVParamEQ400 = 53,
    TVParamEQ800 = 54,
    TVParamEQ1k6 = 55,
    TVParamEQ3k2 = 56,
    TVParamEQ6k4 = 57,
    TVParamEQLvl = 58,

    /* Octave / Pitch Shifter */
    TVParamOctMode = 59,
    TVParamOctDry = 60,
    TVParamOctMix = 61,
    TVParamOctTone = 62,

    /* Auto-Wah / Envelope Filter */
    TVParamWahMode = 63,
    TVParamWahSens = 64,
    TVParamWahReso = 65,
    TVParamWahRange = 66,
    TVParamWahMix = 67,

    /* Lo-Fi / Vintage Tape */
    TVParamLoFiDrive = 68,
    TVParamLoFiCrush = 69,
    TVParamLoFiWobble = 70,
    TVParamLoFiTone = 71,
    TVParamLoFiMix = 72,

    /* Stereo Output Mode */
    TVParamStereoMode = 73,  /* 0: Mono, 1: Stereo, 2: Wide */
    TVParamStereoWidth = 74, /* 0..200 % */

    /* Dual-IR Cab & Wet/Dry Blend */
    TVParamCabBlend = 75,  /* 0..100 % (A <-> B) */
    TVParamCabDry = 76,    /* 0..100 % (dry blend for piezo + body IR) */
    TVParamCabSpread = 77, /* 0..100 % (stereo pan A=L, B=R) */

    /* Tempo & Delay Note-Division Sync */
    TVParamTempoBPM = 78,  /* 40..240 BPM */
    TVParamDelaySync = 79, /* 0: Free, 1: 1/2, 2: 1/4, 3: 1/8D, 4: 1/8, 5: 1/16 */

    TVParamCount = 80
};

/* Block IDs for chain ordering */
enum {
    TVBlockGate = 0,
    TVBlockComp = 1,
    TVBlockDrive = 2,
    TVBlockAmp = 3,
    TVBlockCab = 4,
    TVBlockMod = 5,
    TVBlockDelay = 6,
    TVBlockReverb = 7,
    TVBlockDenoise = 8,
    TVBlockEQ = 9,
    TVBlockOct = 10,
    TVBlockWah = 11,
    TVBlockLoFi = 12,
    TVBlockCount = 13
};

NAMEngineRef NAMEngineCreate(void);
void NAMEngineDestroy(NAMEngineRef);
void NAMEnginePrepare(NAMEngineRef, double sampleRate, int maxFrames);
void NAMEngineReset(NAMEngineRef);
void NAMEngineSetOutputFade(NAMEngineRef, bool muted);
bool NAMEngineLoadModel(NAMEngineRef, const char *path);
bool NAMEngineLoadIR(NAMEngineRef, const float *samples, int count);
bool NAMEngineLoadIRB(NAMEngineRef, const float *samples, int count);
void NAMEngineSetParam(NAMEngineRef, int id, float value);
void NAMEngineSetChainOrder(NAMEngineRef, const int *order, int count);
void NAMEngineProcess(NAMEngineRef, const float *in, float *outL, float *outR, int frames);
void NAMEngineProcessStereo(NAMEngineRef, const float *inL, const float *inR, float *outL, float *outR, int frames);

/* Spectral Denoiser noise-profile controls */
void NAMEngineStartNoiseLearn(NAMEngineRef, float seconds); /* <= 0 cancels */
void NAMEngineClearNoiseProfile(NAMEngineRef);
int NAMEngineGetNoiseLearnState(NAMEngineRef);     /* 0: empty, 1: learning, 2: ready */
float NAMEngineGetNoiseLearnProgress(NAMEngineRef); /* 0.0 .. 1.0 */
int NAMEngineGetNoiseProfile(NAMEngineRef, float *outBins, int maxBins);
void NAMEngineSetNoiseProfile(NAMEngineRef, const float *bins, int count);

/* Chromatic Tuner controls */
void NAMEngineSetTunerEnabled(NAMEngineRef, bool enabled, bool mute);
void NAMEngineGetTunerState(NAMEngineRef, float *outFreqHz, float *outClarity);

/* Stereo Phrase Looper controls (standalone allocates storage; AUv3 uses 0 RAM) */
void NAMEngineEnableLooper(NAMEngineRef, double maxSeconds);
void NAMEngineLooperAction(NAMEngineRef, int action); /* 0:cycle, 1:stop, 2:clear, 3:undo, 4:play */
void NAMEngineLooperSetLevel(NAMEngineRef, float level);
int NAMEngineGetLooperState(NAMEngineRef);
float NAMEngineGetLooperProgress(NAMEngineRef);
int NAMEngineGetLooperLength(NAMEngineRef);
int NAMEngineCopyLooperAudio(NAMEngineRef, float *outL, float *outR, int maxFrames);

#ifdef __cplusplus
}
#endif