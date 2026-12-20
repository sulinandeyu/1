// PT020-PRINT. Float32, unassociated extended sRGB, Lab D65.
// Clipping happens only at the final SDR export. No original/print mixing.
#include "ODDPrint.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

typedef struct {float x, y, z;} V;
typedef struct {float L, C, H, y, peak;} Mask;
typedef struct {float x, a, b;} Knot;
typedef struct {float x, end, a,b,c,d;} Segment;
typedef struct {
    int w,h,n;
    V *p;
    Mask *mask;
    float *weight, *l, *fine, *broad, *scratch, *mean, *variance;
} Tile;

static inline float limit(float x,float a,float b){return fminf(b,fmaxf(a,x));}
static inline float ramp(float x,float a,float b){
    float t=limit((x-a)/(b-a),0,1);
    return t*t*(3-2*t);
}
static inline float decode(float x){
    float v=fabsf(x);
    return v<=.04045f? x/12.92f : copysignf(powf((v+.055f)/1.055f,2.4f),x);
}
static inline float encode(float x){
    float v=fabsf(x);
    return v<=.0031308f? x*12.92f : copysignf(1.055f*powf(v,1/2.4f)-.055f,x);
}
static float fLab(float x){return x>216.f/24389?cbrtf(x):x*(841.f/108)+4.f/29;}
static float iLab(float x){return x>6.f/29?x*x*x:(x-4.f/29)*(108.f/841);}
static V toLab(V p){
    float r=decode(p.x),g=decode(p.y),b=decode(p.z);
    float x=fLab(.43388736f*r+.376224f*g+.18988866f*b);
    float y=fLab(.212639f*r+.71516865f*g+.07219232f*b);
    float z=fLab(.01775004f*r+.10944763f*g+.8728024f*b);
    return (V){116*y-16,500*(x-y),200*(y-z)};
}
static V fromLab(V p){
    float v=(p.x+16)/116, x=iLab(v+p.y/500),y=iLab(v),z=iLab(v-p.z/200);
    return (V){encode(3.080399f*x-1.5373832f*y-.5430159f*z),
               encode(-.92122334f*x+1.8759675f*y+.04525585f*z),
               encode(.05287394f*x-.20397697f*y+1.151103f*z)};
}
static void convert(Tile t,int lab){
    for(int i=0;i<t.n;i++)t.p[i]=lab?toLab(t.p[i]):fromLab(t.p[i]);
}
static V gains(V p,V k){
    return (V){encode(k.x*decode(p.x)),encode(k.y*decode(p.y)),encode(k.z*decode(p.z))};
}
static V mix(V x,V y,float k){
    return (V){x.x+(y.x-x.x)*k,x.y+(y.y-x.y)*k,x.z+(y.z-x.z)*k};
}
static V readCube(const float *p){return (V){p[0],p[1],p[2]};}
static V cube(V p,const float *table){
    float r=p.x*32,g=p.y*32,b=p.z*32;
    int x=(int)limit(r,0,31),y=(int)limit(g,0,31),z=(int)limit(b,0,31);
    V row[4];
    for(int i=0;i<4;i++){
        const float *q=table+3*(x+33*(y+(i%2)+33*(z+i/2)));
        row[i]=mix(readCube(q),readCube(q+3),r-x);
    }
    return mix(mix(row[0],row[1],g-y),mix(row[2],row[3],g-y),b-z);
}
enum {SOFTLIGHT,MULTIPLY,SCREEN,OVERLAY,HARDLIGHT};
static float hard(float x,float s){return s<=.5f?2*x*s:1-2*(1-x)*(1-s);}
static float paint(float x,float s,int mode){
    switch(mode){
        case MULTIPLY:return x*s;
        case SCREEN:return 1-(1-x)*(1-s);
        case OVERLAY:return hard(s,x);
        case HARDLIGHT:return hard(x,s);
    }
    float d=x<0?x:(x>1?1-x:x*(1-x));
    float white=x<0?4*x:(x<=.25f?((16*x-12)*x+4)*x:(x>1?1+(x-1)*.5f:sqrtf(x)));
    return x+(2*s-1)*(s<=.5f?d:white-x);
}
static V blend(V x,int mode,V s,float k){
    return mix(x,(V){paint(x.x,s.x,mode),paint(x.y,s.y,mode),paint(x.z,s.z,mode)},k);
}
static float curve(float x,const Segment *s,int n){
    int j=0;
    while(j<n-1 && x>s[j].end)j++;
    Segment k=s[j];
    float u=k.end-k.x, t=x-k.x;
    if(x<k.x || x>k.end)return k.d+t*((k.a*u+k.b)*u+k.c);
    return k.d+t*(k.c+t*(k.b+t*k.a));
}
static Knot interpolate(float x,const Knot *v,int n){
    int j=0;
    while(j<n-2 && x>v[j+1].x)j++;
    Knot a=v[j],b=v[j+1];
    float k=limit((x-a.x)/(b.x-a.x),0,1);
    return (Knot){x,a.a+(b.a-a.a)*k,a.b+(b.b-a.b)*k};
}
static V grade(V p,const Knot *v,int n){
    Knot k=interpolate(p.x,v,n);
    return (V){p.x,p.y+k.a,p.z+k.b};
}
static V density(V p,float k){return (V){p.x,p.y*k,p.z*k};}
static V rotate(V p,float rad){
    float c=cosf(rad),s=sinf(rad);
    return (V){p.x,c*p.y-s*p.z,s*p.y+c*p.z};
}
static float hue(V p){
    float hi=fmaxf(p.x,fmaxf(p.y,p.z)),lo=fminf(p.x,fminf(p.y,p.z));
    float span=hi-lo+1.1920929e-7f;
    float h=hi==p.x?(p.y-p.z)/span:hi==p.y?2+(p.z-p.x)/span:4+(p.x-p.y)/span;
    return (h<0?h+6:h)*60;
}
static float channel(float mid,float amp,float x){
    float t=2*(x-6*floorf(x/6));
    return mid-amp*limit(fminf(t-3,9-t),-1,1);
}
static V wheel(V p,const Knot *v,int n){
    float hi=fmaxf(p.x,fmaxf(p.y,p.z)),lo=fminf(p.x,fminf(p.y,p.z));
    Knot k=interpolate(hue(p),v,n);
    float h=(k.x+k.a)/60,mid=(hi+lo)*.5f,amp=(hi-lo)*.5f*(1+k.b/100);
    return (V){channel(mid,amp,h),channel(mid,amp,h+4),channel(mid,amp,h+2)};
}

// Match OpenCV BORDER_REFLECT_101, including thumbnails smaller than the support.
static inline int reflect(int i,int n){
    if(i>=0 && i<n)return i;
    if(n==1)return 0;
    i=abs(i)%(2*n-2);
    return i<n?i:2*n-2-i;
}
static void box(Tile t,const float *src,float *dst,int r){
    int w=t.w,h=t.h;
    double k=1.0/(2*r+1);
    for(int y=0;y<h;y++){
        double sum=0;
        const float *row=src+w*y;
        for(int i=-r;i<=r;i++)sum+=row[reflect(i,w)];
        for(int x=0;x<w;x++){
            t.scratch[y*w+x]=(float)(sum*k);
            sum+=(double)row[reflect(x+r+1,w)]-row[reflect(x-r,w)];
        }
    }
    for(int x=0;x<w;x++){
        double sum=0;
        const float *col=t.scratch+x;
        for(int i=-r;i<=r;i++)sum+=col[w*reflect(i,h)];
        for(int y=0;y<h;y++){
            dst[y*w+x]=(float)(sum*k);
            sum+=(double)col[w*reflect(y+r+1,h)]-col[w*reflect(y-r,h)];
        }
    }
}
static void gauss(Tile t,float *dst,float sigma){
    int r=(int)nearbyintf(4*sigma);
    float k[177],sum=0;
    for(int j=-r;j<=r;j++){k[j+r]=expf(-.5f*j*j/(sigma*sigma));sum+=k[j+r];}
    for(int j=0;j<=2*r;j++)k[j]/=sum;
    // Row accumulation keeps the inner loop contiguous in both passes.
    for(int pass=0;pass<2;pass++){
        const float *src=pass?t.scratch:t.l;
        float *out=pass?dst:t.scratch;
        memset(out,0,sizeof(float)*t.n);
        for(int y=0;y<t.h;y++)for(int j=-r;j<=r;j++){
            float gain=k[j+r];
            const float *v=src+(pass?reflect(y+j,t.h):y)*t.w;
            float *d=out+y*t.w;
            int left=pass?0:(int)limit(-j,0,t.w),right=pass?t.w:(int)limit(t.w-j,0,t.w);
            for(int x=0;x<left;x++)d[x]+=v[reflect(x+j,t.w)]*gain;
            for(int x=left;x<right;x++)d[x]+=v[pass?x:x+j]*gain;
            for(int x=right;x<t.w;x++)d[x]+=v[reflect(x+j,t.w)]*gain;
        }
    }
}
static void peak(Tile t){
    for(int i=0;i<t.n;i++)t.l[i]=t.mask[i].L;
    gauss(t,t.fine,5);
    for(int i=0;i<t.n;i++)t.mask[i].peak=t.l[i]-t.fine[i];
}
static void smooth(Tile t,float *out,float radius,float sigma){
    if(!radius){memcpy(out,t.l,t.n*sizeof(float));return;}
    if(!sigma){gauss(t,out,radius);return;}
    box(t,t.l,t.mean,(int)radius);
    for(int i=0;i<t.n;i++)out[i]=t.l[i]*t.l[i];
    box(t,out,t.variance,(int)radius);
    for(int i=0;i<t.n;i++){
        float v=fmaxf(0,t.variance[i]-t.mean[i]*t.mean[i]);
        float a=v/(v+sigma*sigma);
        t.variance[i]=a;t.mean[i]*=1-a;
    }
    box(t,t.variance,out,(int)radius);
    box(t,t.mean,t.mean,(int)radius);
    for(int i=0;i<t.n;i++)out[i]=out[i]*t.l[i]+t.mean[i];
}
static void detail(Tile t,float r,float s,float broad,float u,float gain,const float *weight){
    for(int i=0;i<t.n;i++)t.l[i]=t.p[i].x;
    smooth(t,t.fine,r,s);
    smooth(t,t.broad,broad,u);
    for(int i=0;i<t.n;i++)t.p[i].x+=(t.fine[i]-t.broad[i])*gain*(weight?weight[i]:1);
}

#include "ODDStyles.inc"

int odd_margin(int style){
    return style>=0 && style<12 ? margins[style] : -1;
}
static uint8_t byte(float x){return (uint8_t)nearbyintf(limit(x,0,1)*255);}
int odd_print(int style,const float *table,int count,const float *p,int np,
              const float *src,uint8_t *out,int w,int h,int x0,int y0,int W,int H){
    if(!p || !src || !out || np!=13 || odd_margin(style)<0)return 0;
    if(w<1 || h<1 || (int64_t)w*h>4194304 || x0<0 || y0<0 || W<w || H<h || x0>W-w || y0>H-h)return 0;
    if((style==5 || style==7 || style==9 || style==11) && (!table || count!=33*33*33*3))return 0;
    for(int i=0;i<np;i++)if(!isfinite(p[i]))return 0;
    int n=w*h,ok=1;
    float *a=malloc(sizeof(float)*n*7);
    V *pixels=malloc(sizeof(V)*n);
    Mask *masks=malloc(sizeof(Mask)*n);
    if(!a || !pixels || !masks){free(a);free(pixels);free(masks);return 0;}
    Tile t={w,h,n,pixels,masks,a,a+n,a+2*n,a+3*n,a+4*n,a+5*n,a+6*n};
    for(int i=0;i<n;i++){
        V x=readCube(src+4*i),q=toLab(x);
        t.mask[i]=(Mask){q.x,hypotf(q.y,q.z),hue(x),1000.f*(y0+i/w+.5f)/H,0};
        t.p[i]=x;
    }
    int lab=layers(t,style,table,p);
    int correction=0;
    for(int j=1;j<=7;j++)correction|=p[j]!=0;
    if(correction || p[12]){
        if(!lab)convert(t,1);
        lab=1;
        if(p[12])detail(t,1,3,9,5,p[12]/100,NULL);
        for(int i=0;i<n;i++){
            V q=t.p[i];
            // L* adjustments at 15, 50, 85. Endpoints are independent.
            float u=ramp(q.x,15,50),v=ramp(q.x,50,85);
            q.x+=p[1]*(1-u)+p[2]*(u-v)+p[3]*v;
            if(p[7] && p[10]>0 && p[11]>0){
                float dx=((x0+i%w+.5f)/W-p[8])/p[10]-.5f;
                float dy=((y0+i/w+.5f)/H-p[9])/p[11]-.5f;
                q.x+=p[7]*expf(-4*(dx*dx+dy*dy));
            }
            q=density(q,1+p[4]/100);
            q.y+=p[5];q.z+=p[6];t.p[i]=q;
        }
    }
    if(lab)convert(t,0);
    for(int i=0;i<n;i++){
        V v=t.p[i];
        if(!isfinite(v.x)||!isfinite(v.y)||!isfinite(v.z)){ok=0;break;}
        out[4*i]=byte(v.x);out[4*i+1]=byte(v.y);out[4*i+2]=byte(v.z);out[4*i+3]=255;
    }
    free(masks);free(pixels);free(a);
    return ok;
}
