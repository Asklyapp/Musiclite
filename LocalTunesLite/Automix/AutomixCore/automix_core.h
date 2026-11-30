// AutomixCore: plans and renders beat-matched transitions between two songs.
// Plain C interface so Swift can call it through a bridging header.
//
// The idea (the same one Apple-style "AutoMix" and offline DJ renderers use):
//   1. Pick an exit point in the outgoing song and an entry point in the incoming one, on bar lines.
//   2. Pin every incoming beat to the matching outgoing beat (a time map) and stretch ONLY the incoming
//      song with Rubber Band, then ease it back to its own tempo.
//   3. Mix the two with a bass swap and loudness matching, and write the result to a short file.
//   4. The player plays song A, switches to that file (identical audio at the splice), then switches to song B.
#ifndef AUTOMIX_CORE_H
#define AUTOMIX_CORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------------------------
// Analysis (automix_analyze.cpp). The caller decodes a whole song to mono float (22050 Hz is what the code is tuned for) and gets back
// tempo, a beat grid for the whole song, bar lines, loudness curves, sections and the key. Handle-based: call am_analyze, read the
// results with the accessors, then am_analysis_free.
// ---------------------------------------------------------------------------------------------
#define AM_CURVE_STEP 0.25               // seconds per curve entry (curves start at time 0)
enum {
    AM_CURVE_FULL = 0,                   // whole band, byte = dB + 64 relative to the song's loud level
    AM_CURVE_LOW = 1,                    // < 150 Hz (kick / bass)
    AM_CURVE_MID = 2,                    // 300 Hz - 3 kHz
    AM_CURVE_HIGH = 3,                   // > 3 kHz
    AM_CURVE_PERC = 4,                   // the percussive part (drums) of the spectrum, dB + 64
    AM_CURVE_VOCAL = 5,                  // 0...255: how voice-like (harmonic mid-range, syllabic) the sound is
    AM_NCURVES = 6
};
// Section kinds (6th value of every section record)
enum { AM_SEC_VERSE = 0, AM_SEC_DROP = 1, AM_SEC_BREAK = 2, AM_SEC_INTRO = 3, AM_SEC_OUTRO = 4 };

typedef struct AMAnalysisInfo {
    double period;           // median seconds per beat
    double tempoConf;        // sharpness of the beat (peak / mean of the folded onset histogram)
    double musicStart, musicEnd;
    double refDb;            // loud level of the song (dB re full scale), the reference of the curves
    int32_t key;             // 0...11 major, 12...23 minor, -1 unknown
    double keyConf;
    int32_t nBeats;
    int32_t downClass;       // the most common bar phase (the bar list is the exact answer)
    double downConf;
    double clarity;          // onsets on the beats / onsets between the beats
    int32_t nCurve;          // entries per curve
    double curveStep;
    int32_t nSections;       // 6 doubles each: start, end, energy dB, vocal 0..1, drum dB, kind
    double attackBiasMs;     // how far the tracker's grid was moved to sit on the real attacks
    double attackConf;
    int32_t nBars;           // entries of the bar list
    int32_t phaseChanges;    // how often the bar phase changes inside the song (0 for a song with a steady bar structure)
} AMAnalysisInfo;

void* am_analyze(const float* mono, int64_t n, double sampleRate);      // NULL if the song is too short / empty
void am_analysis_info(const void* h, AMAnalysisInfo* out);
void am_analysis_beats(const void* h, double* dst);                      // info.nBeats doubles
void am_analysis_bars(const void* h, int32_t* dst);                      // info.nBars beat indices: beat list positions that start a bar
void am_analysis_curve(const void* h, int32_t which, uint8_t* dst);      // info.nCurve bytes
void am_analysis_sections(const void* h, double* dst);                   // info.nSections * 6 doubles
void am_analysis_free(void* h);

#define AM_MAX_PINS 33

// Transition styles ("recipes"). The planner scores every style for the pair of songs and keeps the best one.
//   Beat-locked blends: both songs are brought to a shared tempo (the outgoing song takes most of the change, glides into it over a few
//   beats, the incoming song takes the rest and glides back to its own tempo afterwards) and every beat is pinned to the other song's beat.
//   LONG_BLEND   32-beat overlap with a bass swap (tempo and key match: sounds like one song)
//   BLEND        16-beat overlap with a bass swap (the general-purpose blend)
//   SHORT_BLEND  8-beat overlap (a quick bar-aligned handover; good when both songs have busy vocals)
//   Styles that do not need matching tempos (the old song leaves on a bar line, the new song lands on its own bar line, unstretched):
//   FILTER_FADE, ECHO_OUT, CUT, SOFT_BLEND, LOOP_ROLL, RISER, WASHOUT, TAPE_STOP
//   LOOP_BRIDGE  the end of the old song is rebuilt: its last bar(s) are looped while the tempo glides to the NEW song's tempo, the new
//                song's hats and kick are teased in on the grid it just created, then the new song drops (what Apple / Spotify automix do)
//   STUTTER_DROP a vocal word / hit from the old song is chopped and repeated (quarters, eighths, sixteenths) with the new song's drum hits
//                between the repeats, a riser underneath, a gap, then the new song drops
//   BACKSPIN     the old song is rewound like a record spun backwards, the new song drops on the one
enum {
    AM_STYLE_LONG_BLEND = 0,
    AM_STYLE_BLEND = 1,
    AM_STYLE_SHORT_BLEND = 2,
    AM_STYLE_FILTER_FADE = 3,
    AM_STYLE_ECHO_OUT = 4,
    AM_STYLE_CUT = 5,
    AM_STYLE_SOFT_BLEND = 6,
    AM_STYLE_LOOP_ROLL = 7,
    AM_STYLE_RISER = 8,
    AM_STYLE_WASHOUT = 9,
    AM_STYLE_TAPE_STOP = 10,
    AM_STYLE_LOOP_BRIDGE = 11,
    AM_STYLE_STUTTER_DROP = 12,
    AM_STYLE_BACKSPIN = 13,
    AM_STYLE_SLOW_FADE = 14,   // loud / heavy song into a soft one: the old song is stretched slower and slower under a closing filter while the soft song rises
    AM_STYLE_COUNT = 15
};
// Short readable name of a style ("long blend", "echo out", ...), for the log.
const char* am_style_name(int32_t style);

typedef struct AMSong {
    const double* beats;      // whole-song beat times (seconds), ascending
    int32_t nBeats;
    const int32_t* bars;      // beat-list index of every bar start (ascending)
    int32_t nBars;
    double duration;          // seconds
    double musicStart;        // first audible moment
    double musicEnd;          // last audible moment
    int32_t key;              // 0...11 major, 12...23 minor, -1 unknown
    double keyConf;
    double clarity;           // how clear the beat is (on-beat / off-beat onset ratio)
    double tempoConf;
    double curveStep;         // seconds per entry of the curves below (they start at time 0)
    int32_t nCurve;
    const uint8_t* full;      // loudness, byte = dB + 64 relative to the song's loud level
    const uint8_t* low;       // bass band
    const uint8_t* mid;       // mid band (300 Hz - 3 kHz)
    const uint8_t* high;      // > 3 kHz
    const uint8_t* perc;      // the drums (percussive part), dB + 64
    const uint8_t* vocal;     // 0...255: how voice-like the sound is
    const double* sections;   // 6 doubles per section: start, end, energy dB, vocal 0..1, drum dB, kind (AM_SEC_*)
    int32_t nSections;
} AMSong;

// Effects layered on a transition (bit flags). They are applied to one song's audio only and never move a beat.
enum {
    AM_FX_NONE = 0,
    AM_FX_RISER = 1,          // outgoing song: rising high-pass + flanger over the 4 beats before the cue
    AM_FX_FILTER = 2,         // outgoing song: low-pass closes from 2 beats before the cue
    AM_FX_ECHO = 4,           // outgoing song: its last beat and a half is thrown into a tempo-synced echo that rings out under the new song
    AM_FX_NOISE = 8,          // a synthesized white-noise sweep builds into the cue
    AM_FX_IMPACT = 16,        // a sub-bass hit + short noise burst on the cue (the "drop")
    AM_FX_DUCK = 32,          // the outgoing song ducks briefly on every kick of the new song (sidechain feel)
    AM_FX_COUNT = 6
};
// Names of the effects set in a mask, comma separated ("none" for an empty mask).
void am_fx_describe(int32_t mask, char* buf, int32_t cap);

typedef struct AMPlan {
    int32_t ok;
    int32_t L;                // beats in the overlap (8, 16 or 32)
    int32_t cuePulse;         // beat of the overlap at which the incoming cue lands (L / 2)
    int32_t aIdx0;            // outgoing beat index where the overlap starts
    double bIdx0;             // incoming beat index pinned to it
    double bStep;             // incoming beats per outgoing beat: 1, 0.5 (half-time) or 2 (double-time)
    double aStart, aEnd;      // outgoing song times where the overlap starts / ends
    double bStart, bEnd;      // incoming song times pinned to aStart / aEnd
    double bCue;              // incoming song time of the cue
    double ratio;             // incoming source seconds consumed per output second during the lock
    double cost;
    double fileStart;         // outgoing song time of the rendered file's first frame
    double aFrom, aTo;        // outgoing audio (song seconds) the renderer needs
    double bFrom, bTo;        // incoming audio (song seconds) the renderer needs
    double aBeats[AM_MAX_PINS];   // beat-locked: pinned outgoing beat times (L + 1). Other styles: the outgoing beats aIdx0 ... aIdx0 + 16 (bar line `aIdxExit` is entry 16 - lead)
    double bBeats[AM_MAX_PINS];   // beat-locked: pinned incoming beat times (L + 1). Other styles: the incoming beats from the cue (cue = entry 0)
    int32_t style;            // AM_STYLE_*
    double period;            // outgoing beat length in seconds
    double styleCost[AM_STYLE_COUNT];   // best cost found for each style (1e9 = style not possible for this pair)
    double mVocal;            // 0...1: how much both songs have vocals / leads at the same time
    double mClash;            // key clash (0 = compatible)
    double mTempoGap;         // |log(tempo ratio)| of the closest tempo match (0 = same tempo)
    double mBeatQ;            // 0...1: how clear and steady both songs' beats are
    double mCalm;             // 0...1: how calm / beatless the pair is
    int32_t fx;               // AM_FX_* bit mask, layered on the transition
    // ---- added with the DJ upgrade
    double vA;                // beat-locked: outgoing source seconds per output second during the overlap (1 = the outgoing song is not stretched)
    int32_t aRamp;            // beat-locked: beats before aIdx0 over which the outgoing tempo glides from 1 to vA
    double rhoB;              // beat-locked: stretch of the incoming song at the start of the overlap (it eases back to 1 afterwards)
    int32_t aIdxExit;         // beat index (outgoing) of the bar line the outgoing song leaves on (bridge / landing styles)
    int32_t bridgeBeats;      // LOOP_BRIDGE / STUTTER_DROP: beats of the bridge
    int32_t loopBeats;        // LOOP_BRIDGE: beats of the loop unit
    double bPeriod;           // incoming beat length at the cue (bridge styles)
    double bridgeGlide;       // LOOP_BRIDGE: tempo change the outgoing loop goes through (log ratio, + = speeds up)
    double mExitEnergy, mEntryEnergy, mEntryRise;   // 0...12 scale / dB: what the planner saw at the two ends
    double mExitVocal, mEntryVocal, mEntryPerc;     // 0...1 at the exit / entry, dB of drums at the entry
    double mSplit;            // share of the tempo change the outgoing song takes (0...1)
    double aPre[8];           // beat-locked: the 8 outgoing beats before aBeats[0] (the tempo glide region)
} AMPlan;

// Chooses the best transition. `notBefore` = earliest outgoing-song time at which the rendered file may begin.
// Returns 1 and fills `out` (out->ok = 1) if a good transition exists, otherwise 0.
int32_t am_plan(const AMSong* a, const AMSong* b, double notBefore, AMPlan* out);
// Same, but never picks a style whose bit is set in excludeMask (bit i = style i), and prefers a style other than `lastStyle` (-1 = none).
int32_t am_plan_ex(const AMSong* a, const AMSong* b, double notBefore, uint32_t excludeMask, int32_t lastStyle, AMPlan* out);
int32_t am_plan_excluding(const AMSong* a, const AMSong* b, double notBefore, uint32_t excludeMask, AMPlan* out);
// Same, but only considers one style (AM_STYLE_*). For tests and for forcing a recipe while debugging.
int32_t am_plan_style(const AMSong* a, const AMSong* b, double notBefore, int32_t style, AMPlan* out);
// Writes one line into buf (at most cap bytes, always 0-terminated) saying why the plan has its style. For the log only.
void am_plan_describe(const AMPlan* p, char* buf, int32_t cap);

typedef struct AMAudio {
    const float* left;
    const float* right;       // may equal `left` for mono
    int64_t frames;
    double sampleRate;
    double startTime;         // song time of frame 0
} AMAudio;

typedef struct AMRenderInfo {
    int32_t status;           // 0 = ok, otherwise a failure code (see automix_core.cpp)
    double sampleRate;        // of the rendered audio (= the outgoing song's rate)
    int64_t frames;
    double fileStart;         // outgoing song time of frame 0
    double cueTime;           // file time at which the incoming cue lands (switch "now playing" to the incoming song)
    double blendEnd;          // file time at which the outgoing song is fully gone
    double spliceTime;        // file time at which the player can hand over to the plain incoming song
    double spliceSong;        // incoming song time at spliceTime
    double lagMs;             // beat-locked blends: the shift applied to the incoming song to line its kicks up with the outgoing song's (ms, + = it was moved later; 0 = measurement refused or within its noise). Other styles: how far the incoming song was moved to sit on the outgoing grid
    double lagConf;           // how clear that measurement was
    double residualMs;        // measured drift of the beats between the first and second half after correction
    double trimDb;            // loudness trim applied to the incoming song
    double peak;              // peak of the mix before limiting
    int32_t knots;            // number of entries in the file-time -> incoming-song-time map
    double gridFixA;          // beat-locked blends: how far the outgoing song's measured kicks drift from its beat grid over the blend (ms, after refinement 0 = grid followed the kicks)
    double gridFixB;          // same for the incoming song; 0 when the grid was used as it came
} AMRenderInfo;

// flags: bit0 = skip beat-offset correction, bit1 = output the incoming song only, bit2 = output the outgoing song only (testing).
// Returns an opaque handle (NULL on failure; info->status says why). Free it with am_render_free.
void* am_render(const AMPlan* plan, const AMAudio* a, const AMAudio* b, int32_t flags, AMRenderInfo* info);
void am_render_copy(const void* handle, float* left, float* right);
// Map from file time to incoming-song time (piecewise linear), valid from the incoming song's entry onward.
int32_t am_render_knot(const void* handle, int32_t i, double* fileTime, double* songTime);
void am_render_free(void* handle);

#ifdef __cplusplus
}
#endif
#endif
