#ifndef DEVDOCK_DSP_H
#define DEVDOCK_DSP_H

#include <CoreAudio/CoreAudioTypes.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DD_EQ_BANDS 10

/// A 10-band graphic equalizer whose sound matches its curve.
///
/// The ten sliders sit at 31.25 Hz ... 16 kHz (one octave apart). Nine constant-Q peaking
/// filters and a high shelf realize them; their gains come from a small least-squares solver,
/// so the cascade's real response passes through the slider points (within half a dB at the
/// band centres) instead of the bands piling up on each other. A preamp takes off the curve's
/// peak and a stereo-linked lookahead limiter keeps the output at or below full scale.
/// Coefficient and preamp changes glide over about 8 ms, so presets and drags never click.
/// At flat the output is the input, delayed by dd_eq_latency_frames, bit for bit.
///
/// Create, configure and destroy it on the main thread. dd_eq_process runs on the audio thread
/// and never allocates, locks or calls into libm.
typedef struct DDEqualizer DDEqualizer;

DDEqualizer *dd_eq_create(double sampleRate);
void dd_eq_destroy(DDEqualizer *eq);

/// Main thread. gainsDB holds DD_EQ_BANDS slider values in dB (±12). The audio thread glides to
/// the new design.
void dd_eq_set_gains(DDEqualizer *eq, const float *gainsDB);

/// Main thread. How much of the curve's peak the preamp takes off: 1 (the default) keeps the
/// output's peak level at or under the input's.
void dd_eq_set_headroom(DDEqualizer *eq, float headroom);

/// Main thread. The device's rate changed: redesigns for it. The audio thread switches at once
/// (no glide) and starts from clean filter and limiter state.
void dd_eq_set_sample_rate(DDEqualizer *eq, double sampleRate);

/// Main thread. 0 fades the output to silence over 10 ms; 1 fades it back in. A new equalizer
/// starts silent and fades in.
void dd_eq_set_output_enabled(DDEqualizer *eq, int enabled);

/// Main thread. The limiter's lookahead: the output lags the input by this many frames.
int dd_eq_latency_frames(DDEqualizer *eq);

/// Main thread. The deepest limiter gain reduction since the last call, in dB (0 or positive).
float dd_eq_take_limiter_reduction_db(DDEqualizer *eq);

/// Any thread. Frames processed so far, for stall checks.
unsigned long long dd_eq_frames_processed(DDEqualizer *eq);

/// Audio thread. Reads 32-bit float tap audio starting at input buffer firstInputBuffer (the
/// buffers before it are the output device's own inputs, which are never read) and writes 32-bit
/// float output, interleaved or not. A stereo input on a mono output is mixed down; a mono input
/// feeds the first two outputs. Output channels past the input stay silent.
void dd_eq_process(DDEqualizer *eq, const AudioBufferList *input, int firstInputBuffer,
                   AudioBufferList *output);

/// Main thread. Copies the most recent `count` output samples (the mean of the first two output
/// channels), oldest first. Returns how many were copied (fewer until enough audio has played).
int dd_eq_copy_recent(DDEqualizer *eq, float *dest, int count);

/// Main thread. Seconds of unbroken silence on the input, for the permission watchdog.
double dd_eq_silent_seconds(DDEqualizer *eq);

/// Main thread. Starts the silence count over, for when the IO was stopped on purpose.
void dd_eq_reset_silence(DDEqualizer *eq);

/// Main thread. 1 once any non-silent input has arrived, else 0.
int dd_eq_has_heard_audio(DDEqualizer *eq);

/// Main thread, pure. Designs the equalizer for gainsDB at sampleRate and writes the filters'
/// combined response, in dB, at each of the `count` frequencies. Returns the preamp in dB (0 or
/// negative), which the response leaves out. Exactly what dd_eq_process would do.
float dd_eq_response(const float *gainsDB, double sampleRate, float headroom,
                     const double *freqsHz, float *outDB, int count);

/// Pure. 1 if the band can be realized at this sample rate, 0 if it's left out (its centre is too
/// close to Nyquist on a low-rate device).
int dd_eq_band_available(int band, double sampleRate);

/// A mono capture buffer for live transcription and the Default visualizer: the audio thread
/// writes what a tap hears, one reader drains it. About 20 seconds at 48 kHz; a reader that falls
/// further behind skips ahead to recent audio.
typedef struct DDCapture DDCapture;

DDCapture *dd_capture_create(void);
void dd_capture_destroy(DDCapture *capture);

/// Audio thread. Mixes the tap input (from buffer firstInputBuffer on) down to mono and stores
/// it. Silences the output, if any.
void dd_capture_write(DDCapture *capture, const AudioBufferList *input, int firstInputBuffer,
                      AudioBufferList *output);

/// Reader thread. Copies up to maxCount samples not read yet, oldest first. Returns the count.
int dd_capture_read(DDCapture *capture, float *dest, int maxCount);

/// Reader thread (or before reading starts). Skips everything written so far.
void dd_capture_skip_to_end(DDCapture *capture);

/// Any thread. Copies the newest `count` samples, oldest first, without moving the reader.
/// Returns how many were copied.
int dd_capture_copy_recent(DDCapture *capture, float *dest, int count);

/// Any thread. 1 once any non-silent input has arrived, else 0.
int dd_capture_has_heard_audio(DDCapture *capture);

#ifdef __cplusplus
}
#endif

#endif
