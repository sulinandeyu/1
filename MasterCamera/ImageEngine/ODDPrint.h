#pragma once
#include <stdint.h>
#ifdef _WIN32
#define ODD_PUBLIC __declspec(dllexport)
#else
#define ODD_PUBLIC
#endif

// Input is straight, display-encoded extended sRGB float RGBA, top row first.
// Tiles include odd_margin() pixels of overlap. Output is opaque sRGB RGBA8.
// Parameters: first ink gain delta, shadow/middle/high L* excursions,
// chroma %, a*, b*, focus L*, focus rectangle x,y,w,h, detail %.
ODD_PUBLIC int odd_margin(int style);
ODD_PUBLIC int odd_print(int style, const float *table, int tableCount,
                         const float *params, int paramCount,
                         const float *input, uint8_t *output,
                         int width, int height, int x0, int y0, int fullWidth, int fullHeight);

// PT021: 52 controls, 96 measurements, 12 intent values, 9 verdict values.
// trace stores 40 stages x 12 values. masks are optional 40 x width x height.
ODD_PUBLIC int odd_trace(int style,const float *table,int count,const float *p,int np,
                         const float *src,uint8_t *out,int w,int h,int x,int y,int W,int H,
                         float *trace,uint8_t *masks);
ODD_PUBLIC int odd_measure(const float *src,const uint8_t *print,int w,int h,
                           const float *focus,float *features);
ODD_PUBLIC void odd_target(const float *a,const float *c,float *goal);
ODD_PUBLIC void odd_step(const float *a,const float *c,const float *current,const float *goal,
                          const float *prior,float *next);
ODD_PUBLIC void odd_assess(const float *a,const float *candidate,const float *goal,float *loss);

// PT022-INK. 64 controls (see controls.json); modes 0 and 1 explore
// measured light hierarchy and material/colour separation. prior must be
// 64 floats including the ROI. Pass C for current at first, then D.
ODD_PUBLIC void odd_adapt(int style,int direction,const float *a,const float *c,
                           const float *current,const float *goal,const float *prior,float *next);

// PT023.1 — masks are generated once in oriented A coordinates. Append
// the integral atlas (96*96*6 values in [0,255]) to 96 controls for print.
// The C ABI never retains a pointer owned by the caller.
ODD_PUBLIC int odd_field(const float *src,int w,int h,const float *focus,const float *person,const float *salience,float *atlas);
ODD_PUBLIC int odd_zones(const float *src,const uint8_t *out,int w,int h,const float *atlas,float *zones);
ODD_PUBLIC int odd_intent(const float *a,const float *zonesA,float *g,float *desired);
ODD_PUBLIC int odd_develop(int style,int direction,const float *a,const float *c,const float *v,const float *g,const float *prior,const float *zonesA,const float *desired,const float *zonesCurrent,float *next);
ODD_PUBLIC int odd_review(const float *a,const float *v,const float *g,const float *zonesA,const float *desired,const float *zonesCurrent,float *loss);
