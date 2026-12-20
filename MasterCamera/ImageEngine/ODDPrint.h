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
