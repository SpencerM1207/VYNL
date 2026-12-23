#include "DevDockDSP.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* ---- Constants ---- */

#define DD_MAX_CHANNELS 8
#define DD_RING_SIZE 8192u /* power of two; the analyzer reads the newest 4096 */
#define DD_SILENCE_THRESHOLD 1.0e-5f
#define DD_PI 3.14159265358979323846

/* Filter bank and solver. */
#define DD_Q 1.0                  /* every peaking band; constant-Q, not exposed */
#define DD_SOLVER_ITERATIONS 6
#define DD_SOLVER_DELTA 0.01      /* dB, for the central-difference Jacobian */
#define DD_SOLVER_LAMBDA 1.0e-3
#define DD_SOLVER_CLAMP 30.0      /* dB per filter; alternating ±12 sliders need about ±27 */
#define DD_SLIDER_LIMIT 24.0
#define DD_IDENTITY_SLIDER 0.005  /* every slider under this: the design is the identity */
#define DD_MAX_POINTS (2 * DD_EQ_BANDS - 1)

/* Audio thread. */
#define DD_CHUNK 256
#define DD_GLIDE_STAGE_SECONDS 0.004 /* two stages: settles like one 8 ms glide, without the corner */
#define DD_STATE_FLOOR 1.0e-20
#define DD_SNAP_EPSILON 1.0e-10
#define DD_CEILING 1.0f
#define DD_LIM_MAX 512
#define DD_LIM_RING 1024u /* power of two, larger than DD_LIM_MAX + 1 */
#define DD_BOX_RESUM_FRAMES 4096u

typedef struct {
    double b0, b1, b2, a1, a2; /* normalized by a0; the identity is {1, 0, 0, 0, 0} */
} DDCoef;

/* Everything the audio thread needs, published as one unit under a sequence lock. */
typedef struct {
    DDCoef band[DD_EQ_BANDS];
    int identity[DD_EQ_BANDS];
    /* Each band at 0 dB with its own poles (b == a): sounds like the identity, and is what a
       band glides toward on its way to or from the identity. Gliding a low band's poles to z = 0
       would ring; this way the poles stay put and only the zeros move. */
    DDCoef zeroDB[DD_EQ_BANDS];
    DDCoef glide[DD_EQ_BANDS]; /* band, or zeroDB where band is the identity */
    double preamp;         /* linear */
    double smoothK;        /* per-frame step of each of the two glide stages */
    double release;        /* limiter release per frame, about 60 ms */
    double releaseMinStep; /* the release never moves slower than this, so it ends on time */
    double fadeStep;       /* per frame: a full fade in 10 ms */
    double invL;
    int limL;              /* lookahead in frames */
    unsigned generation;   /* bumped by a sample rate change */
} DDSnapshot;

struct DDEqualizer {
    /* Main thread only. */
    double sampleRate;
    float gainsDB[DD_EQ_BANDS];
    float headroom;
    unsigned generation;

    /* Written by the main thread under the sequence lock, copied by the audio thread. */
    DDSnapshot shared;
    atomic_uint sequence;
    atomic_int outputEnabled;

    /* Audio thread only. */
    DDSnapshot target;
    int haveSnapshot;
    unsigned appliedSequence;
    DDCoef mid[DD_EQ_BANDS]; /* first glide stage */
    DDCoef cur[DD_EQ_BANDS]; /* second glide stage: what the filters use */
    double midPreamp;
    double curPreamp;
    int smoothing;
    double fade;
    double z[DD_EQ_BANDS][DD_MAX_CHANNELS][2];
    /* Limiter. */
    float delay[DD_MAX_CHANNELS][DD_LIM_RING];
    float reqRing[DD_LIM_RING];  /* per-frame gain needed to stay under the ceiling */
    float holdRing[DD_LIM_RING]; /* min of reqRing over the last L + 1 frames */
    unsigned limPos;
    int reqBelow;  /* entries under 1 in the last L + 1 of reqRing */
    float reqMin;  /* their minimum */
    int holdBelow; /* entries under 1 in the last L of holdRing */
    double boxSum; /* their sum */
    unsigned sinceResum;
    double gPrev;
    double work[DD_MAX_CHANNELS][DD_CHUNK];

    /* Audio thread writes, main thread reads. */
    float ring[DD_RING_SIZE];
    atomic_uint ringWrite; /* total samples written; wraps */
    atomic_ullong silentFrames;
    atomic_int heardAudio;
    atomic_ullong framesProcessed;
    atomic_uint minLimiterGainBits; /* a float's bits; positive floats order like their bits */
};

/* ---- Filter design (main thread) ---- */

static double dd_center(int band) {
    return 1000.0 * pow(2.0, (double)(band - 5)); /* 31.25 Hz ... 16 kHz */
}

int dd_eq_band_available(int band, double sampleRate) {
    if (band < 0 || band >= DD_EQ_BANDS || !(sampleRate > 0.0)) return 0;
    if (dd_center(band) > 0.4 * sampleRate) return 0;
    if (band == DD_EQ_BANDS - 1 && sampleRate < 40000.0) return 0;
    return 1;
}

static DDCoef dd_identity(void) {
    DDCoef c = { 1.0, 0.0, 0.0, 0.0, 0.0 };
    return c;
}

static int dd_is_identity(const DDCoef *c) {
    return c->b0 == 1.0 && c->b1 == 0.0 && c->b2 == 0.0 && c->a1 == 0.0 && c->a2 == 0.0;
}

/* RBJ Audio EQ Cookbook: peaking for bands 0-8, a high shelf (S = 1) for band 9. */
static DDCoef dd_band_coef(int band, double gainDB, double fs) {
    double A = pow(10.0, gainDB / 40.0);
    double b0, b1, b2, a0, a1, a2;
    if (band < DD_EQ_BANDS - 1) {
        double f0 = dd_center(band);
        if (f0 > 0.45 * fs) f0 = 0.45 * fs;
        double w0 = 2.0 * DD_PI * f0 / fs;
        double cw = cos(w0);
        double alpha = sin(w0) / (2.0 * DD_Q);
        b0 = 1.0 + alpha * A;
        b1 = -2.0 * cw;
        b2 = 1.0 - alpha * A;
        a0 = 1.0 + alpha / A;
        a1 = -2.0 * cw;
        a2 = 1.0 - alpha / A;
    } else {
        double f0 = dd_center(DD_EQ_BANDS - 2) * sqrt(2.0); /* about 11.3 kHz */
        if (f0 > 0.42 * fs) f0 = 0.42 * fs;
        double w0 = 2.0 * DD_PI * f0 / fs;
        double cw = cos(w0);
        double alpha = sin(w0) / 2.0 * sqrt(2.0); /* S = 1 */
        double sq = 2.0 * sqrt(A) * alpha;
        b0 = A * ((A + 1.0) + (A - 1.0) * cw + sq);
        b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cw);
        b2 = A * ((A + 1.0) + (A - 1.0) * cw - sq);
        a0 = (A + 1.0) - (A - 1.0) * cw + sq;
        a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cw);
        a2 = (A + 1.0) - (A - 1.0) * cw - sq;
    }
    DDCoef c = { b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0 };
    return c;
}

/* The exact magnitude of one biquad, in dB, at phi = sin^2(w/2) (the RBJ cookbook form, which
   keeps its precision at low frequencies on high-rate devices, unlike expanding in cos w). */
static double dd_coef_db(const DDCoef *c, double phi) {
    double bs = c->b0 + c->b1 + c->b2;
    double as = 1.0 + c->a1 + c->a2;
    double num = bs * bs - 4.0 * (c->b0 * c->b1 + 4.0 * c->b0 * c->b2 + c->b1 * c->b2) * phi
        + 16.0 * c->b0 * c->b2 * phi * phi;
    double den = as * as - 4.0 * (c->a1 + 4.0 * c->a2 + c->a1 * c->a2) * phi
        + 16.0 * c->a2 * phi * phi;
    if (num < 1e-300) num = 1e-300;
    if (den < 1e-300) den = 1e-300;
    return 10.0 * log10(num / den);
}

static double dd_phi(double f, double fs) {
    double s = sin(DD_PI * f / fs);
    return s * s;
}

/* Piecewise linear in dB against log2 f through the slider points, flat past the ends. */
static double dd_target(const double *sliders, double f) {
    double x = log2(f / dd_center(0));
    if (x <= 0.0) return sliders[0];
    if (x >= (double)(DD_EQ_BANDS - 1)) return sliders[DD_EQ_BANDS - 1];
    int i = (int)floor(x);
    double t = x - (double)i;
    return sliders[i] * (1.0 - t) + sliders[i + 1] * t;
}

/* Solves A x = b in place (n x n, row-major), Gaussian elimination with partial pivoting.
   Returns 0 if A is singular. */
static int dd_solve(double A[DD_EQ_BANDS][DD_EQ_BANDS], double *b, double *x, int n) {
    for (int col = 0; col < n; col++) {
        int pivot = col;
        for (int row = col + 1; row < n; row++) {
            if (fabs(A[row][col]) > fabs(A[pivot][col])) pivot = row;
        }
        if (fabs(A[pivot][col]) < 1e-300) return 0;
        if (pivot != col) {
            for (int k = 0; k < n; k++) {
                double t = A[col][k];
                A[col][k] = A[pivot][k];
                A[pivot][k] = t;
            }
            double t = b[col];
            b[col] = b[pivot];
            b[pivot] = t;
        }
        for (int row = col + 1; row < n; row++) {
            double factor = A[row][col] / A[col][col];
            for (int k = col; k < n; k++) A[row][k] -= factor * A[col][k];
            b[row] -= factor * b[col];
        }
    }
    for (int row = n - 1; row >= 0; row--) {
        double sum = b[row];
        for (int k = row + 1; k < n; k++) sum -= A[row][k] * x[k];
        x[row] = sum / A[row][row];
    }
    return 1;
}

typedef struct {
    DDCoef band[DD_EQ_BANDS];
    int identity[DD_EQ_BANDS];
    double preampDB;
} DDDesign;

/* The cascade's response in dB at one frequency. */
static double dd_design_db(const DDDesign *d, double f, double fs) {
    double phi = dd_phi(f, fs);
    double total = 0.0;
    for (int k = 0; k < DD_EQ_BANDS; k++) {
        if (!d->identity[k]) total += dd_coef_db(&d->band[k], phi);
    }
    return total;
}

/* Finds filter gains whose combined response passes through the slider curve: Gauss-Newton on
   the exact digital magnitudes at the band centres (weight 1) and the midpoints between them
   (weight 0.5). Then the preamp that takes off the response's peak. */
static void dd_design(const float *gainsDB, double fs, double headroom, DDDesign *out) {
    double sliders[DD_EQ_BANDS];
    int any = 0;
    for (int k = 0; k < DD_EQ_BANDS; k++) {
        double s = gainsDB != NULL ? (double)gainsDB[k] : 0.0;
        if (!isfinite(s)) s = 0.0;
        if (s > DD_SLIDER_LIMIT) s = DD_SLIDER_LIMIT;
        if (s < -DD_SLIDER_LIMIT) s = -DD_SLIDER_LIMIT;
        sliders[k] = s;
        if (fabs(s) >= DD_IDENTITY_SLIDER) any = 1;
        out->band[k] = dd_identity();
        out->identity[k] = 1;
    }
    out->preampDB = 0.0;
    if (!any || !(fs > 0.0)) return;

    int active[DD_EQ_BANDS];
    int n = 0;
    for (int k = 0; k < DD_EQ_BANDS; k++) {
        if (dd_eq_band_available(k, fs)) active[n++] = k;
    }
    if (n == 0) return;

    /* Evaluation points: active centres, then the geometric midpoints between them. All are at
       or below min(16 kHz, 0.42 fs) because an active centre is at most 0.4 fs. */
    double phi[DD_MAX_POINTS], weight[DD_MAX_POINTS], goal[DD_MAX_POINTS];
    int m = 0;
    for (int j = 0; j < n; j++) {
        double f = dd_center(active[j]);
        phi[m] = dd_phi(f, fs);
        weight[m] = 1.0;
        goal[m] = dd_target(sliders, f);
        m++;
    }
    for (int j = 0; j + 1 < n; j++) {
        double f = sqrt(dd_center(active[j]) * dd_center(active[j + 1]));
        phi[m] = dd_phi(f, fs);
        weight[m] = 0.5;
        goal[m] = dd_target(sliders, f);
        m++;
    }

    double g[DD_EQ_BANDS];
    for (int j = 0; j < n; j++) g[j] = sliders[active[j]];

    for (int iteration = 0; iteration < DD_SOLVER_ITERATIONS; iteration++) {
        double total[DD_MAX_POINTS];
        double J[DD_MAX_POINTS][DD_EQ_BANDS];
        for (int i = 0; i < m; i++) total[i] = 0.0;
        for (int j = 0; j < n; j++) {
            DDCoef c = dd_band_coef(active[j], g[j], fs);
            DDCoef up = dd_band_coef(active[j], g[j] + DD_SOLVER_DELTA, fs);
            DDCoef down = dd_band_coef(active[j], g[j] - DD_SOLVER_DELTA, fs);
            for (int i = 0; i < m; i++) {
                total[i] += dd_coef_db(&c, phi[i]);
                J[i][j] = (dd_coef_db(&up, phi[i]) - dd_coef_db(&down, phi[i]))
                    / (2.0 * DD_SOLVER_DELTA);
            }
        }
        double A[DD_EQ_BANDS][DD_EQ_BANDS];
        double rhs[DD_EQ_BANDS];
        double step[DD_EQ_BANDS];
        for (int r = 0; r < n; r++) {
            double sum = 0.0;
            for (int i = 0; i < m; i++) sum += J[i][r] * weight[i] * (goal[i] - total[i]);
            rhs[r] = sum;
            for (int c = 0; c < n; c++) {
                double s = 0.0;
                for (int i = 0; i < m; i++) s += J[i][r] * weight[i] * J[i][c];
                A[r][c] = s + (r == c ? DD_SOLVER_LAMBDA : 0.0);
            }
        }
        if (!dd_solve(A, rhs, step, n)) break;
        for (int j = 0; j < n; j++) {
            double next = g[j] + step[j];
            if (!isfinite(next)) next = g[j];
            if (next > DD_SOLVER_CLAMP) next = DD_SOLVER_CLAMP;
            if (next < -DD_SOLVER_CLAMP) next = -DD_SOLVER_CLAMP;
            g[j] = next;
        }
    }

    for (int j = 0; j < n; j++) {
        out->band[active[j]] = dd_band_coef(active[j], g[j], fs);
        out->identity[active[j]] = 0;
    }

    /* Preamp: the response's peak on a 1/24-octave grid from 20 Hz. */
    double top = 0.45 * fs < 20000.0 ? 0.45 * fs : 20000.0;
    double peak = -1e9;
    for (int i = 0;; i++) {
        double f = 20.0 * pow(2.0, (double)i / 24.0);
        if (f > top) break;
        double db = dd_design_db(out, f, fs);
        if (db > peak) peak = db;
    }
    out->preampDB = -headroom * (peak > 0.0 ? peak : 0.0);
}

float dd_eq_response(const float *gainsDB, double sampleRate, float headroom,
                     const double *freqsHz, float *outDB, int count) {
    DDDesign design;
    dd_design(gainsDB, sampleRate, (double)headroom, &design);
    if (freqsHz != NULL && outDB != NULL && sampleRate > 0.0) {
        for (int i = 0; i < count; i++) {
            outDB[i] = (float)dd_design_db(&design, freqsHz[i], sampleRate);
        }
    }
    return (float)design.preampDB;
}

/* Main thread: design for the current settings and publish the snapshot. */
static void dd_publish(DDEqualizer *eq) {
    double fs = eq->sampleRate;
    DDDesign design;
    dd_design(eq->gainsDB, fs, (double)eq->headroom, &design);

    DDSnapshot next;
    memset(&next, 0, sizeof next);
    for (int k = 0; k < DD_EQ_BANDS; k++) {
        next.band[k] = design.band[k];
        next.identity[k] = design.identity[k];
        next.zeroDB[k] = dd_eq_band_available(k, fs) ? dd_band_coef(k, 0.0, fs) : dd_identity();
        next.glide[k] = design.identity[k] ? next.zeroDB[k] : design.band[k];
    }
    next.preamp = design.preampDB == 0.0 ? 1.0 : pow(10.0, design.preampDB / 20.0);
    next.smoothK = 1.0 - exp(-1.0 / (DD_GLIDE_STAGE_SECONDS * fs));
    next.release = 1.0 - exp(-1.0 / (0.06 * fs));
    next.releaseMinStep = 0.02 * next.release;
    next.fadeStep = 1.0 / (0.01 * fs);
    int L = (int)lround(0.0015 * fs);
    if (L < 1) L = 1;
    if (L > DD_LIM_MAX) L = DD_LIM_MAX;
    next.limL = L;
    next.invL = 1.0 / (double)L;
    next.generation = eq->generation;

    /* Sequence lock: odd while writing, even when the set is complete. */
    unsigned sequence = atomic_load_explicit(&eq->sequence, memory_order_relaxed);
    atomic_store_explicit(&eq->sequence, sequence + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    eq->shared = next;
    atomic_store_explicit(&eq->sequence, sequence + 2u, memory_order_release);
}

DDEqualizer *dd_eq_create(double sampleRate) {
    DDEqualizer *eq = calloc(1, sizeof(DDEqualizer));
    if (eq == NULL) return NULL;
    eq->sampleRate = sampleRate > 0.0 ? sampleRate : 48000.0;
    eq->headroom = 1.0f;
    eq->generation = 1;
    atomic_init(&eq->sequence, 0u);
    atomic_init(&eq->outputEnabled, 1); /* starts at fade 0, so it fades in */
    atomic_init(&eq->ringWrite, 0u);
    atomic_init(&eq->silentFrames, 0ull);
    atomic_init(&eq->heardAudio, 0);
    atomic_init(&eq->framesProcessed, 0ull);
    float one = 1.0f;
    unsigned bits;
    memcpy(&bits, &one, sizeof bits);
    atomic_init(&eq->minLimiterGainBits, bits);
    eq->fade = 0.0;
    dd_publish(eq);
    return eq;
}

void dd_eq_destroy(DDEqualizer *eq) {
    free(eq);
}

void dd_eq_set_gains(DDEqualizer *eq, const float *gainsDB) {
    if (eq == NULL || gainsDB == NULL) return;
    memcpy(eq->gainsDB, gainsDB, sizeof eq->gainsDB);
    dd_publish(eq);
}

void dd_eq_set_headroom(DDEqualizer *eq, float headroom) {
    if (eq == NULL || !isfinite(headroom)) return;
    eq->headroom = headroom < 0.0f ? 0.0f : headroom;
    dd_publish(eq);
}

void dd_eq_set_sample_rate(DDEqualizer *eq, double sampleRate) {
    if (eq == NULL || !(sampleRate > 0.0) || sampleRate == eq->sampleRate) return;
    eq->sampleRate = sampleRate;
    eq->generation++;
    dd_publish(eq);
}

void dd_eq_set_output_enabled(DDEqualizer *eq, int enabled) {
    if (eq == NULL) return;
    atomic_store_explicit(&eq->outputEnabled, enabled ? 1 : 0, memory_order_release);
}

int dd_eq_latency_frames(DDEqualizer *eq) {
    if (eq == NULL) return 0;
    int L = (int)lround(0.0015 * eq->sampleRate);
    if (L < 1) L = 1;
    if (L > DD_LIM_MAX) L = DD_LIM_MAX;
    return L;
}

float dd_eq_take_limiter_reduction_db(DDEqualizer *eq) {
    if (eq == NULL) return 0.0f;
    float one = 1.0f;
    unsigned oneBits;
    memcpy(&oneBits, &one, sizeof oneBits);
    unsigned bits = atomic_exchange_explicit(&eq->minLimiterGainBits, oneBits, memory_order_relaxed);
    float gain;
    memcpy(&gain, &bits, sizeof gain);
    if (!(gain > 0.0f) || gain >= 1.0f) return gain >= 1.0f ? 0.0f : 120.0f;
    return -20.0f * log10f(gain);
}

unsigned long long dd_eq_frames_processed(DDEqualizer *eq) {
    if (eq == NULL) return 0ull;
    return atomic_load_explicit(&eq->framesProcessed, memory_order_relaxed);
}

/* ---- Audio thread ---- */

static void dd_reset_filters(DDEqualizer *eq) {
    memset(eq->z, 0, sizeof eq->z);
}

static void dd_reset_limiter(DDEqualizer *eq) {
    memset(eq->delay, 0, sizeof eq->delay);
    for (unsigned i = 0; i < DD_LIM_RING; i++) {
        eq->reqRing[i] = 1.0f;
        eq->holdRing[i] = 1.0f;
    }
    eq->limPos = 0;
    eq->reqBelow = 0;
    eq->reqMin = 1.0f;
    eq->holdBelow = 0;
    eq->boxSum = (double)eq->target.limL;
    eq->sinceResum = 0;
    eq->gPrev = 1.0;
}

/* Adopt the newest complete snapshot, if the main thread published one. */
static void dd_refresh(DDEqualizer *eq) {
    unsigned before = atomic_load_explicit(&eq->sequence, memory_order_acquire);
    if ((before & 1u) != 0 || (eq->haveSnapshot && before == eq->appliedSequence)) return;

    DDSnapshot copy = eq->shared;
    atomic_thread_fence(memory_order_acquire);
    unsigned after = atomic_load_explicit(&eq->sequence, memory_order_relaxed);
    if (before != after) return; /* torn read; try again next callback */

    int snap = !eq->haveSnapshot || copy.generation != eq->target.generation;
    eq->target = copy;
    eq->appliedSequence = before;
    eq->haveSnapshot = 1;
    if (snap) {
        /* First design, or a new sample rate: jump straight there from clean state. */
        for (int k = 0; k < DD_EQ_BANDS; k++) eq->cur[k] = eq->mid[k] = copy.band[k];
        eq->curPreamp = eq->midPreamp = copy.preamp;
        eq->smoothing = 0;
        dd_reset_filters(eq);
        dd_reset_limiter(eq);
    } else {
        /* A band coming out of the identity starts from its 0 dB form, which is the same thing
           while its state is zero. */
        for (int k = 0; k < DD_EQ_BANDS; k++) {
            if (!copy.identity[k] && dd_is_identity(&eq->cur[k])) {
                eq->cur[k] = eq->mid[k] = copy.zeroDB[k];
            }
        }
        eq->smoothing = 1;
    }
}

/* Finishes a glide once every coefficient is within reach of its target. */
static void dd_finish_smoothing(DDEqualizer *eq) {
    if (!eq->smoothing) return;
    double worst = fabs(eq->curPreamp - eq->target.preamp);
    double d = fabs(eq->midPreamp - eq->target.preamp);
    if (d > worst) worst = d;
    for (int k = 0; k < DD_EQ_BANDS; k++) {
        /* A band that's off and staying off never runs, so it never moves toward its 0 dB
           form; it's already where it ends up. (Counting it kept the glide on forever after
           flat was published twice.) */
        if (eq->target.identity[k] && dd_is_identity(&eq->cur[k])) continue;
        const DDCoef *t = &eq->target.glide[k];
        for (int stage = 0; stage < 2; stage++) {
            const DDCoef *c = stage ? &eq->cur[k] : &eq->mid[k];
            d = fabs(c->b0 - t->b0); if (d > worst) worst = d;
            d = fabs(c->b1 - t->b1); if (d > worst) worst = d;
            d = fabs(c->b2 - t->b2); if (d > worst) worst = d;
            d = fabs(c->a1 - t->a1); if (d > worst) worst = d;
            d = fabs(c->a2 - t->a2); if (d > worst) worst = d;
        }
    }
    if (worst >= DD_SNAP_EPSILON) return;
    for (int k = 0; k < DD_EQ_BANDS; k++) {
        eq->cur[k] = eq->mid[k] = eq->target.band[k];
        if (eq->target.identity[k]) {
            /* The band has reached its 0 dB form and its leftover state has died away to a
               tiny fraction of the signal. Drop it so flat is bit-exact again at once. */
            for (int c = 0; c < DD_MAX_CHANNELS; c++) {
                eq->z[k][c][0] = 0.0;
                eq->z[k][c][1] = 0.0;
            }
        }
    }
    eq->curPreamp = eq->midPreamp = eq->target.preamp;
    eq->smoothing = 0;
}

static int dd_band_needed(const DDEqualizer *eq, int k, int channels) {
    if (!eq->target.identity[k] || !dd_is_identity(&eq->cur[k])) return 1;
    for (int c = 0; c < channels; c++) {
        if (fabs(eq->z[k][c][0]) > DD_STATE_FLOOR || fabs(eq->z[k][c][1]) > DD_STATE_FLOOR) return 1;
    }
    return 0;
}

/* One band over a chunk, all channels, gliding its coefficients if a change is under way. */
static void dd_run_band(DDEqualizer *eq, int k, int channels, int frames) {
    DDCoef c = eq->cur[k];
    if (eq->smoothing) {
        /* Two one-pole stages in series: the coefficients glide with no corner at the start, so
           even a low bass note's waveform bends smoothly into the new curve. */
        const DDCoef t = eq->target.glide[k];
        DDCoef m = eq->mid[k];
        const double K = eq->target.smoothK;
        for (int n = 0; n < frames; n++) {
            m.b0 += K * (t.b0 - m.b0);
            m.b1 += K * (t.b1 - m.b1);
            m.b2 += K * (t.b2 - m.b2);
            m.a1 += K * (t.a1 - m.a1);
            m.a2 += K * (t.a2 - m.a2);
            c.b0 += K * (m.b0 - c.b0);
            c.b1 += K * (m.b1 - c.b1);
            c.b2 += K * (m.b2 - c.b2);
            c.a1 += K * (m.a1 - c.a1);
            c.a2 += K * (m.a2 - c.a2);
            for (int ch = 0; ch < channels; ch++) {
                double *z = eq->z[k][ch];
                double x = eq->work[ch][n];
                double y = c.b0 * x + z[0];
                z[0] = c.b1 * x - c.a1 * y + z[1];
                z[1] = c.b2 * x - c.a2 * y;
                eq->work[ch][n] = y;
            }
        }
        eq->mid[k] = m;
        eq->cur[k] = c;
    } else if (channels == 2) {
        /* Stereo: both chains in one loop, so their dependency chains overlap. Same arithmetic,
           same order per channel, so the output is bit for bit what the general loop gives. */
        double l0 = eq->z[k][0][0], l1 = eq->z[k][0][1];
        double r0 = eq->z[k][1][0], r1 = eq->z[k][1][1];
        double *wl = eq->work[0], *wr = eq->work[1];
        for (int n = 0; n < frames; n++) {
            double xl = wl[n], xr = wr[n];
            double yl = c.b0 * xl + l0;
            double yr = c.b0 * xr + r0;
            l0 = c.b1 * xl - c.a1 * yl + l1;
            r0 = c.b1 * xr - c.a1 * yr + r1;
            l1 = c.b2 * xl - c.a2 * yl;
            r1 = c.b2 * xr - c.a2 * yr;
            wl[n] = yl;
            wr[n] = yr;
        }
        eq->z[k][0][0] = l0;
        eq->z[k][0][1] = l1;
        eq->z[k][1][0] = r0;
        eq->z[k][1][1] = r1;
    } else {
        for (int ch = 0; ch < channels; ch++) {
            double z0 = eq->z[k][ch][0];
            double z1 = eq->z[k][ch][1];
            double *w = eq->work[ch];
            for (int n = 0; n < frames; n++) {
                double x = w[n];
                double y = c.b0 * x + z0;
                z0 = c.b1 * x - c.a1 * y + z1;
                z1 = c.b2 * x - c.a2 * y;
                w[n] = y;
            }
            eq->z[k][ch][0] = z0;
            eq->z[k][ch][1] = z1;
        }
    }
}

typedef struct {
    float *ptr[DD_MAX_CHANNELS];
    UInt32 stride[DD_MAX_CHANNELS];
    int channels;
    UInt32 frames;
} DDChannelMap;

/* Maps buffers [first, mNumberBuffers) into up to DD_MAX_CHANNELS channel pointers. */
static void dd_map(const AudioBufferList *list, UInt32 first, DDChannelMap *map) {
    map->channels = 0;
    map->frames = 0;
    int haveFrames = 0;
    if (list == NULL) return;
    for (UInt32 i = first; i < list->mNumberBuffers; i++) {
        const AudioBuffer *buffer = &list->mBuffers[i];
        UInt32 channels = buffer->mNumberChannels;
        if (buffer->mData == NULL || channels == 0) continue;
        UInt32 frames = buffer->mDataByteSize / (UInt32)(sizeof(float) * channels);
        if (!haveFrames || frames < map->frames) {
            map->frames = frames;
            haveFrames = 1;
        }
        for (UInt32 c = 0; c < channels && map->channels < DD_MAX_CHANNELS; c++) {
            map->ptr[map->channels] = (float *)buffer->mData + c;
            map->stride[map->channels] = channels;
            map->channels++;
        }
    }
}

static UInt32 dd_first_input(const AudioBufferList *input, int firstInputBuffer) {
    if (input == NULL || input->mNumberBuffers == 0) return 0;
    UInt32 first = firstInputBuffer > 0 ? (UInt32)firstInputBuffer : 0u;
    /* Fewer buffers than expected: the tap is the last one. */
    if (first >= input->mNumberBuffers) first = input->mNumberBuffers - 1u;
    return first;
}

static void dd_silence(AudioBufferList *output) {
    if (output == NULL) return;
    for (UInt32 i = 0; i < output->mNumberBuffers; i++) {
        AudioBuffer *buffer = &output->mBuffers[i];
        if (buffer->mData != NULL) memset(buffer->mData, 0, buffer->mDataByteSize);
    }
}

static void dd_note_input(DDEqualizer *eq, float peak, UInt32 frames) {
    if (peak < DD_SILENCE_THRESHOLD) {
        atomic_fetch_add_explicit(&eq->silentFrames, (unsigned long long)frames, memory_order_relaxed);
    } else {
        atomic_store_explicit(&eq->silentFrames, 0ull, memory_order_relaxed);
        atomic_store_explicit(&eq->heardAudio, 1, memory_order_relaxed);
    }
}

/* Silent fast path. When the input is digital silence and nothing inside is still moving (no
   glide, no fade under way, filter state zero, limiter idle, and the delay frames this buffer
   will read are zero), the full path would output zeros and change nothing but positions and
   counters. Do just that. The output was already silenced. Returns 1 if it handled the buffer. */
static int dd_try_silent(DDEqualizer *eq, const DDChannelMap *in, int S, UInt32 frames,
                         float targetFade) {
    if (eq->smoothing || eq->fade != (double)targetFade || eq->reqBelow != 0 || eq->holdBelow != 0
        || eq->gPrev != 1.0) {
        return 0;
    }
    for (int k = 0; k < DD_EQ_BANDS; k++) {
        for (int c = 0; c < S; c++) {
            if (eq->z[k][c][0] != 0.0 || eq->z[k][c][1] != 0.0) return 0;
        }
    }
    for (int c = 0; c < in->channels; c++) {
        const float *p = in->ptr[c];
        const UInt32 s = in->stride[c];
        for (UInt32 n = 0; n < frames; n++) {
            if (p[n * s] != 0.0f) return 0;
        }
    }
    const unsigned M = DD_LIM_RING - 1u;
    const unsigned L = (unsigned)eq->target.limL;
    const unsigned pos = eq->limPos;
    for (int c = 0; c < S; c++) {
        const float *line = eq->delay[c];
        for (unsigned i = 1; i <= L; i++) {
            if (line[(pos - i) & M] != 0.0f) return 0;
        }
    }

    /* What the full path leaves behind: zeros written to the delay line, unity requests in the
       limiter's rings, and zeros in the analyzer ring. Older ring slots are overwritten anyway,
       so a long buffer only needs its newest ring's worth. */
    const unsigned span = frames < DD_LIM_RING ? (unsigned)frames : DD_LIM_RING;
    const unsigned from = pos + (unsigned)frames - span;
    for (unsigned i = 0; i < span; i++) {
        unsigned p = (from + i) & M;
        eq->reqRing[p] = 1.0f;
        eq->holdRing[p] = 1.0f;
        for (int c = 0; c < S; c++) eq->delay[c][p] = 0.0f;
    }
    eq->limPos = pos + (unsigned)frames;
    eq->boxSum = (double)eq->target.limL;
    eq->sinceResum = 0;

    unsigned write = atomic_load_explicit(&eq->ringWrite, memory_order_relaxed);
    const unsigned ringSpan = frames < DD_RING_SIZE ? (unsigned)frames : DD_RING_SIZE;
    const unsigned ringFrom = write + (unsigned)frames - ringSpan;
    for (unsigned i = 0; i < ringSpan; i++) eq->ring[(ringFrom + i) & (DD_RING_SIZE - 1u)] = 0.0f;
    atomic_store_explicit(&eq->ringWrite, write + (unsigned)frames, memory_order_release);
    atomic_fetch_add_explicit(&eq->framesProcessed, (unsigned long long)frames, memory_order_relaxed);
    dd_note_input(eq, 0.0f, frames);
    return 1;
}

void dd_eq_process(DDEqualizer *eq, const AudioBufferList *input, int firstInputBuffer,
                   AudioBufferList *output) {
    if (eq == NULL || output == NULL) return;
    dd_refresh(eq);
    dd_silence(output);

    DDChannelMap out;
    DDChannelMap in;
    dd_map(output, 0, &out);
    dd_map(input, dd_first_input(input, firstInputBuffer), &in);
    if (out.channels == 0) return;
    if (in.channels == 0 || !eq->haveSnapshot) {
        dd_note_input(eq, 0.0f, out.frames);
        atomic_fetch_add_explicit(&eq->framesProcessed, (unsigned long long)out.frames, memory_order_relaxed);
        return;
    }

    UInt32 frames = in.frames < out.frames ? in.frames : out.frames;
    /* Output channels that carry sound. */
    int P;
    if (out.channels == 1) {
        P = 1;
    } else {
        int wanted = in.channels > (in.channels == 1 ? 2 : 0) ? in.channels : (in.channels == 1 ? 2 : 0);
        P = out.channels < wanted ? out.channels : wanted;
    }
    if (P > DD_MAX_CHANNELS) P = DD_MAX_CHANNELS;
    const int downmix = out.channels == 1 && in.channels >= 2;
    const int duplicate = in.channels == 1 && P == 2; /* one state set, copied to both outputs */
    const int S = duplicate ? 1 : P;                  /* channels with their own filter state */

    const float targetFade = atomic_load_explicit(&eq->outputEnabled, memory_order_acquire) ? 1.0f : 0.0f;
    if (dd_try_silent(eq, &in, S, frames, targetFade)) return;

    int needed[DD_EQ_BANDS];
    for (int k = 0; k < DD_EQ_BANDS; k++) needed[k] = dd_band_needed(eq, k, S);

    const DDSnapshot *t = &eq->target;
    const int L = t->limL;
    const unsigned M = DD_LIM_RING - 1u;
    unsigned write = atomic_load_explicit(&eq->ringWrite, memory_order_relaxed);
    const unsigned ringStart = write;
    float peak = 0.0f;
    double check = 0.0;
    double minGain = 1.0;

    for (UInt32 start = 0; start < frames; start += DD_CHUNK) {
        int count = (int)(frames - start < DD_CHUNK ? frames - start : DD_CHUNK);

        /* 1. Gather into double working buffers. */
        if (downmix) {
            const float *l = in.ptr[0];
            const float *r = in.ptr[1];
            UInt32 ls = in.stride[0], rs = in.stride[1];
            for (int n = 0; n < count; n++) {
                float a = l[(start + (UInt32)n) * ls];
                float b = r[(start + (UInt32)n) * rs];
                float ma = fabsf(a), mb = fabsf(b);
                if (ma > peak) peak = ma;
                if (mb > peak) peak = mb;
                eq->work[0][n] = 0.5 * ((double)a + (double)b);
            }
        } else {
            for (int c = 0; c < S; c++) {
                const float *p = in.ptr[c];
                UInt32 s = in.stride[c];
                double *w = eq->work[c];
                for (int n = 0; n < count; n++) {
                    float x = p[(start + (UInt32)n) * s];
                    float mx = fabsf(x);
                    if (mx > peak) peak = mx;
                    w[n] = (double)x;
                }
            }
        }

        /* 2. Preamp. */
        if (eq->smoothing) {
            double m = eq->midPreamp, g = eq->curPreamp;
            const double goal = t->preamp, K = t->smoothK;
            for (int n = 0; n < count; n++) {
                m += K * (goal - m);
                g += K * (m - g);
                for (int c = 0; c < S; c++) eq->work[c][n] *= g;
            }
            eq->midPreamp = m;
            eq->curPreamp = g;
        } else if (eq->curPreamp != 1.0) {
            const double g = eq->curPreamp;
            for (int c = 0; c < S; c++) {
                for (int n = 0; n < count; n++) eq->work[c][n] *= g;
            }
        }

        /* 3. Filters. */
        for (int k = 0; k < DD_EQ_BANDS; k++) {
            if (needed[k]) dd_run_band(eq, k, S, count);
        }

        /* 4. Limiter, fade and output. Fast path: the limiter is idle, nothing in this chunk
           reaches the ceiling and the fade is done, so the output is the delay line. Everything
           in the delay line is under the ceiling too (its frames all needed no reduction). */
        if (eq->reqBelow == 0 && eq->holdBelow == 0 && eq->gPrev == 1.0 && targetFade == 1.0f
            && eq->fade == 1.0) {
            double level = 0.0, chunkCheck = 0.0;
            for (int c = 0; c < S; c++) {
                const double *w = eq->work[c];
                for (int n = 0; n < count; n++) {
                    chunkCheck += w[n];
                    double ax = fabs(w[n]);
                    if (ax > level) level = ax;
                }
            }
            if ((float)level <= DD_CEILING) {
                check += chunkCheck;
                unsigned pos = eq->limPos;
                for (int n = 0; n < count; n++) {
                    eq->reqRing[(pos + (unsigned)n) & M] = 1.0f;
                    eq->holdRing[(pos + (unsigned)n) & M] = 1.0f;
                }
                for (int c = 0; c < S; c++) {
                    float *line = eq->delay[c];
                    const double *w = eq->work[c];
                    float *o = out.ptr[c];
                    UInt32 os = out.stride[c];
                    for (int n = 0; n < count; n++) {
                        unsigned p = pos + (unsigned)n;
                        float d = line[(p - (unsigned)L) & M];
                        line[p & M] = (float)w[n];
                        o[(start + (UInt32)n) * os] = d;
                        if (duplicate) out.ptr[1][(start + (UInt32)n) * out.stride[1]] = d;
                    }
                }
                for (int n = 0; n < count; n++) {
                    UInt32 frame = start + (UInt32)n;
                    float y0 = out.ptr[0][frame * out.stride[0]];
                    float y1 = (P >= 2) ? out.ptr[1][frame * out.stride[1]] : y0;
                    eq->ring[write & (DD_RING_SIZE - 1u)] = (P >= 2) ? 0.5f * (y0 + y1) : y0;
                    write++;
                }
                eq->limPos = pos + (unsigned)count;
                eq->boxSum = (double)L;
                eq->sinceResum = 0;
                continue;
            }
        }
        for (int n = 0; n < count; n++) {
            double level = 0.0;
            for (int c = 0; c < S; c++) {
                double x = eq->work[c][n];
                check += x;
                double ax = fabs(x);
                if (ax > level) level = ax;
            }
            float p = (float)level;
            float req = p > DD_CEILING ? DD_CEILING / p : 1.0f;

            /* hold = min(req) over the last L + 1 frames. */
            unsigned pos = eq->limPos;
            float leaving = eq->reqRing[(pos - (unsigned)L - 1u) & M];
            eq->reqRing[pos & M] = req;
            eq->reqBelow += (req < 1.0f) - (leaving < 1.0f);
            float hold;
            if (eq->reqBelow == 0) {
                eq->reqMin = 1.0f;
                hold = 1.0f;
            } else {
                if (req <= eq->reqMin) {
                    eq->reqMin = req;
                } else if (leaving == eq->reqMin) {
                    float lowest = 1.0f;
                    for (int i = 0; i <= L; i++) {
                        float v = eq->reqRing[(pos - (unsigned)i) & M];
                        if (v < lowest) lowest = v;
                    }
                    eq->reqMin = lowest;
                }
                hold = eq->reqMin;
            }

            /* box = mean of hold over the last L frames: the gain ramps down before the peak. */
            float leavingHold = eq->holdRing[(pos - (unsigned)L) & M];
            eq->holdRing[pos & M] = hold;
            eq->holdBelow += (hold < 1.0f) - (leavingHold < 1.0f);
            eq->boxSum += (double)hold - (double)leavingHold;
            if (++eq->sinceResum >= DD_BOX_RESUM_FRAMES) {
                double sum = 0.0;
                for (int i = 0; i < L; i++) sum += (double)eq->holdRing[(pos - (unsigned)i) & M];
                eq->boxSum = sum;
                eq->sinceResum = 0;
            }
            double box = eq->holdBelow == 0 ? 1.0 : eq->boxSum * t->invL;
            if (box > 1.0) box = 1.0;

            double g;
            if (box < eq->gPrev) {
                g = box;
            } else {
                double stepUp = (box - eq->gPrev) * t->release;
                if (stepUp < t->releaseMinStep) stepUp = t->releaseMinStep;
                g = eq->gPrev + stepUp;
                if (g > box) g = box;
                if (box == 1.0 && g > 1.0 - 1e-7) g = 1.0;
            }
            eq->gPrev = g;
            if (g < minGain) minGain = g;

            if (eq->fade != targetFade) {
                if (eq->fade < targetFade) {
                    eq->fade += t->fadeStep;
                    if (eq->fade > targetFade) eq->fade = targetFade;
                } else {
                    eq->fade -= t->fadeStep;
                    if (eq->fade < targetFade) eq->fade = targetFade;
                }
            }
            const double gain = g * eq->fade;
            const int unity = gain == 1.0;

            float y0 = 0.0f, y1 = 0.0f;
            for (int c = 0; c < S; c++) {
                float *line = eq->delay[c];
                float d = line[(pos - (unsigned)L) & M];
                line[pos & M] = (float)eq->work[c][n];
                float y = unity ? d : (float)((double)d * gain);
                if (y > DD_CEILING) y = DD_CEILING;
                else if (y < -DD_CEILING) y = -DD_CEILING;
                UInt32 frame = start + (UInt32)n;
                out.ptr[c][frame * out.stride[c]] = y;
                if (duplicate) out.ptr[1][frame * out.stride[1]] = y;
                if (c == 0) y0 = y;
                else if (c == 1) y1 = y;
            }
            eq->limPos = pos + 1u;
            eq->ring[write & (DD_RING_SIZE - 1u)] = (P >= 2) ? 0.5f * (y0 + (duplicate ? y0 : y1)) : y0;
            write++;
        }
    }

    if (!isfinite(check)) {
        /* NaN or infinity got in: start over from silence. */
        dd_reset_filters(eq);
        dd_reset_limiter(eq);
        eq->gPrev = 1.0;
        dd_silence(output);
        for (unsigned i = ringStart; i != write; i++) eq->ring[i & (DD_RING_SIZE - 1u)] = 0.0f;
        minGain = 1.0;
    } else {
        /* Keep decaying filter state out of the denormal range. */
        for (int k = 0; k < DD_EQ_BANDS; k++) {
            for (int c = 0; c < S; c++) {
                if (fabs(eq->z[k][c][0]) < DD_STATE_FLOOR) eq->z[k][c][0] = 0.0;
                if (fabs(eq->z[k][c][1]) < DD_STATE_FLOOR) eq->z[k][c][1] = 0.0;
            }
        }
        dd_finish_smoothing(eq);
    }

    atomic_store_explicit(&eq->ringWrite, write, memory_order_release);
    atomic_fetch_add_explicit(&eq->framesProcessed, (unsigned long long)frames, memory_order_relaxed);
    dd_note_input(eq, peak, frames);

    if (minGain < 1.0) {
        float lowest = (float)minGain;
        unsigned bits;
        memcpy(&bits, &lowest, sizeof bits);
        unsigned seen = atomic_load_explicit(&eq->minLimiterGainBits, memory_order_relaxed);
        while (bits < seen &&
               !atomic_compare_exchange_weak_explicit(&eq->minLimiterGainBits, &seen, bits,
                                                      memory_order_relaxed, memory_order_relaxed)) {
        }
    }
}

int dd_eq_copy_recent(DDEqualizer *eq, float *dest, int count) {
    if (eq == NULL || dest == NULL || count <= 0) return 0;
    if ((unsigned)count > DD_RING_SIZE) count = (int)DD_RING_SIZE;

    unsigned end = atomic_load_explicit(&eq->ringWrite, memory_order_acquire);
    unsigned available = end < (unsigned)count ? end : (unsigned)count;
    unsigned start = end - available;
    for (unsigned i = 0; i < available; i++) {
        dest[i] = eq->ring[(start + i) & (DD_RING_SIZE - 1u)];
    }
    return (int)available;
}

double dd_eq_silent_seconds(DDEqualizer *eq) {
    if (eq == NULL) return 0.0;
    unsigned long long frames = atomic_load_explicit(&eq->silentFrames, memory_order_relaxed);
    return (double)frames / eq->sampleRate;
}

void dd_eq_reset_silence(DDEqualizer *eq) {
    if (eq == NULL) return;
    atomic_store_explicit(&eq->silentFrames, 0ull, memory_order_relaxed);
}

int dd_eq_has_heard_audio(DDEqualizer *eq) {
    if (eq == NULL) return 0;
    return atomic_load_explicit(&eq->heardAudio, memory_order_relaxed);
}

/* ---- Capture for live transcription and the Default visualizer ---- */

#define DD_CAPTURE_SIZE 1048576u /* power of two: about 21 s at 48 kHz */

struct DDCapture {
    float ring[DD_CAPTURE_SIZE];
    atomic_ullong written;           /* total samples written; audio thread stores, readers load */
    unsigned long long readPosition; /* reader only */
    atomic_int heardAudio;
};

DDCapture *dd_capture_create(void) {
    DDCapture *capture = calloc(1, sizeof(DDCapture));
    if (capture == NULL) return NULL;
    atomic_init(&capture->written, 0ull);
    atomic_init(&capture->heardAudio, 0);
    capture->readPosition = 0;
    return capture;
}

void dd_capture_destroy(DDCapture *capture) {
    free(capture);
}

void dd_capture_write(DDCapture *capture, const AudioBufferList *input, int firstInputBuffer,
                      AudioBufferList *output) {
    dd_silence(output);
    if (capture == NULL || input == NULL) return;

    DDChannelMap in;
    dd_map(input, dd_first_input(input, firstInputBuffer), &in);
    if (in.channels == 0 || in.frames == 0) return;

    unsigned long long write = atomic_load_explicit(&capture->written, memory_order_relaxed);
    const float scale = 1.0f / (float)in.channels;
    float peak = 0.0f;
    for (UInt32 n = 0; n < in.frames; n++) {
        float sum = 0.0f;
        for (int c = 0; c < in.channels; c++) {
            sum += in.ptr[c][n * in.stride[c]];
        }
        float mono = sum * scale;
        float magnitude = fabsf(mono);
        if (magnitude > peak) peak = magnitude;
        capture->ring[write & (DD_CAPTURE_SIZE - 1u)] = mono;
        write++;
    }
    atomic_store_explicit(&capture->written, write, memory_order_release);
    if (peak >= DD_SILENCE_THRESHOLD) {
        atomic_store_explicit(&capture->heardAudio, 1, memory_order_relaxed);
    }
}

int dd_capture_read(DDCapture *capture, float *dest, int maxCount) {
    if (capture == NULL || dest == NULL || maxCount <= 0) return 0;
    unsigned long long end = atomic_load_explicit(&capture->written, memory_order_acquire);
    unsigned long long start = capture->readPosition;
    /* Fell behind: skip to recent audio, leaving the writer half the ring of room. */
    if (end - start > DD_CAPTURE_SIZE / 2u) start = end - DD_CAPTURE_SIZE / 2u;
    unsigned long long available = end - start;
    if (available > (unsigned long long)maxCount) available = (unsigned long long)maxCount;
    for (unsigned long long i = 0; i < available; i++) {
        dest[i] = capture->ring[(start + i) & (DD_CAPTURE_SIZE - 1u)];
    }
    capture->readPosition = start + available;
    return (int)available;
}

void dd_capture_skip_to_end(DDCapture *capture) {
    if (capture == NULL) return;
    capture->readPosition = atomic_load_explicit(&capture->written, memory_order_acquire);
}

int dd_capture_copy_recent(DDCapture *capture, float *dest, int count) {
    if (capture == NULL || dest == NULL || count <= 0) return 0;
    unsigned long long limit = DD_CAPTURE_SIZE / 2u;
    if ((unsigned long long)count > limit) count = (int)limit;
    unsigned long long end = atomic_load_explicit(&capture->written, memory_order_acquire);
    unsigned long long available = end < (unsigned long long)count ? end : (unsigned long long)count;
    unsigned long long start = end - available;
    for (unsigned long long i = 0; i < available; i++) {
        dest[i] = capture->ring[(start + i) & (DD_CAPTURE_SIZE - 1u)];
    }
    return (int)available;
}

int dd_capture_has_heard_audio(DDCapture *capture) {
    if (capture == NULL) return 0;
    return atomic_load_explicit(&capture->heardAudio, memory_order_relaxed);
}
