// Constants shared by the planner (automix_plan.cpp) and the renderer (automix_core.cpp). Not part of the public C API.
#ifndef AUTOMIX_INTERNAL_H
#define AUTOMIX_INTERNAL_H
namespace amc {
const double kPre = 1.0;          // seconds of pure outgoing song at the start of the file (for an invisible splice)
const double kRelease = 6.48;     // seconds the incoming song takes to return to its own tempo (beat-locked blends)
const double kTailSeconds = 1.6;  // incoming audio kept after the release (for the splice back to the plain song)
const double kSpliceBack = 1.0;   // the file ends this long after the splice point
const int kRampBeats = 8;         // beats over which the outgoing song's tempo glides into the shared tempo
}  // namespace amc
#endif
