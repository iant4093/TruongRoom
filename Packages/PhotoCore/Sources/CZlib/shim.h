// The system zlib (macOS SDK libz; Ubuntu zlib1g-dev), used only by PhotoParsers for
// zlib-framed DEFLATE (document 30; S05 brief C5-4: Apple's Compression framework emits raw
// DEFLATE only). No other target imports it.
#include <zlib.h>
