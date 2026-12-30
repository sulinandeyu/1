#pragma once
#include <stdint.h>
#ifndef ODD_PUBLIC
#ifdef _WIN32
#define ODD_PUBLIC __declspec(dllexport)
#else
#define ODD_PUBLIC
#endif
#endif

// Straight extended sRGB f32 RGBA in top-down order. Caller retains buffers.
// Plan on an area thumbnail. p[0] Carbon, Ochre, Prism or Copper, p[1] 0=C, 4=D.
// Output opaque sRGB8. Include margin on each interior side and discard it.
// Returns 1 for success, 0 on invalid format or allocation failure.
#define PT26_COUNT 96
ODD_PUBLIC int pt26_plan(const float *rgba,int w,int h,float *p,int n);
ODD_PUBLIC int pt26_margin(const float *p,int W,int H);
ODD_PUBLIC int pt26_print(const float *p,const float *rgba,uint8_t *out,
                           int w,int h,int x,int y,int W,int H);
