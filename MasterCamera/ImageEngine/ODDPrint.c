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
    float *trace; V *prev; uint8_t *masks;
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


// Sampled on the decision raster. Lab and linear stages are measured in one
// common extended encoded sRGB domain. No conversion is written back.
static void mark(Tile t,int lab,const float *weight){
    if(!t.trace)return;
    int step=(int)t.trace[0];
    if(step>=39)return;
    float *row=t.trace+12*(step+1);
    double y=0,y2=0,delta=0,r=0,g=0,b=0,coverage=0;
    int dark=0,white=0,overflow=0,changed=0;
    for(int i=0;i<t.n;i++){
        V cur=lab?fromLab(t.p[i]):t.p[i], prev=t.prev[i];
        float v=.2126f*cur.x+.7152f*cur.y+.0722f*cur.z;
        float d=step?(fabsf(cur.x-prev.x)+fabsf(cur.y-prev.y)+fabsf(cur.z-prev.z))/3:0;
        y+=v;y2+=v*v;r+=cur.x;g+=cur.y;b+=cur.z;delta+=d;
        changed+=d>=1.f/255; dark+=v<=0;white+=v>=1;
        overflow+=fmaxf(cur.x,fmaxf(cur.y,cur.z))>1 || fminf(cur.x,fminf(cur.y,cur.z))<0;
        float k=weight?weight[i]:1;
        coverage+=k;
        if(t.masks&&weight)t.masks[step*t.n+i]=(uint8_t)nearbyintf(255*limit(k,0,1));
        t.prev[i]=cur;
    }
    double n=t.n;
    row[0]=y/n; row[1]=sqrt(fmax(0,y2/n-y*y/(n*n)));row[2]=r/n;row[3]=g/n;row[4]=b/n;
    row[5]=delta/n;row[6]=changed/n;row[7]=dark/n;row[8]=white/n;row[9]=overflow/n;
    row[10]=coverage/n;row[11]=weight!=NULL;t.trace[0]=step+1;
}
static const float centers[9]={0,30,60,120,180,225,270,315,360};
static int sector(float h){
    int k=0;
    while(k<7 && h>=centers[k+1])++k;
    return k;
}
static V hueEdit(V x,const float *p,int regional){
    float hi=fmaxf(x.x,fmaxf(x.y,x.z)),lo=fminf(x.x,fminf(x.y,x.z));
    if(hi==lo)return x;
    float h=hue(x);
    int k=sector(h);
    float m=ramp(h,centers[k],centers[k+1]);
    V q=mix(readCube(p+3*k),readCube(p+3*((k+1)%8)),m);
    if(q.x==0 && q.y==0 && q.z==0)return x;
    float L=(hi+lo)*.5f,span=hi-lo;
    // Lightness change in HSL points, weighted by chromatic support at
    // the hue singularity. Scale span to retain HSL saturation.
    float width=1-fabsf(2*L-1);
    // Outside sRGB, width can vanish while chroma is finite. Extend HSL
    // at the gamut boundary without folding extended RGB into the cube.
    float v;
    if(regional){
        // PT023-HSL. The chromatic basis must go continuously to zero
        // at the achromatic singularity, including black and white.
        // For an extended colour keep the excess span outside the
        // bounded HSL cone while moving its in-gamut intersection.
        v=L+q.z*.01f*span;
        float oldWidth=fmaxf(0,width),newWidth=fmaxf(0,1-fabsf(2*v-1));
        span+=(newWidth-oldWidth)*(span/fmaxf(span,oldWidth));
    }else{
        v=L+q.z*.01f*span/fmaxf(width,span);
        if(lo>=0 && hi<=1 && width>0 && v>=0 && v<=1)span*=(1-fabsf(2*v-1))/width;
    }
    float amp=span*.5f*(1+q.y/100),angle=(h+q.x)/60;
    return (V){channel(v,amp,angle),channel(v,amp,angle+4),channel(v,amp,angle+2)};
}
static float spot(int i,int w,int X,int Y,int W,int H,const float *p){
    if(!(p[10]>0 && p[11]>0))return 0;
    float dx=((X+i%w+.5f)/W-p[8])/p[10]-.5f,dy=((Y+i/w+.5f)/H-p[9])/p[11]-.5f;
    return expf(-4*(dx*dx+dy*dy));
}
// Output transform for requested colourimetric rendering. When Lab maps
// outside the display gamut, project the ray towards its own luminance.
// Already representable channels pass unchanged. No mixture with A.
static V display(V x){
    float lo=fminf(x.x,fminf(x.y,x.z)),hi=fmaxf(x.x,fmaxf(x.y,x.z));
    if(lo>=0 && hi<=1)return x;
    float y=limit(.2126f*x.x+.7152f*x.y+.0722f*x.z,0,1);
    float s=1;
    if(lo<0)s=fminf(s,y/(y-lo));
    if(hi>1)s=fminf(s,(1-y)/(hi-y));
    return mix((V){y,y,y},x,s);
}

// PT023-SDR. Extended RGB can contain large negative channel values.
// Project only unrepresentable colours. The neutral axis must be located
// using linear light, not a weighted sum of signed display codes.
static V printSDR(V x){
    if(x.x>=0&&x.x<=1&&x.y>=0&&x.y<=1&&x.z>=0&&x.z<=1)return x;
    V v={decode(x.x),decode(x.y),decode(x.z)};
    float l=.212639f*v.x+.71516865f*v.y+.07219232f*v.z;
    float y=limit(l,0,1),s=1;
    float lo=fminf(v.x,fminf(v.y,v.z)),hi=fmaxf(v.x,fmaxf(v.y,v.z));
    if(lo<0)s=fminf(s,y/(y-lo));
    if(hi>1)s=fminf(s,(1-y)/(hi-y));
    V p=mix((V){y,y,y},v,s);
    return (V){encode(p.x),encode(p.y),encode(p.z)};
}

// PT022-INK. Deltas are relative to the individual operator or additive
// gains on a specific blend. A signed delta is not a final image mix.
// Preserve the exact authored result at zero (including legacy 13/52).
typedef struct {
    V ink;
    float gain;
    int mode[2]; // zero = absent; otherwise one plus the enum
    float blend[2], lut;
    int wheel, grade, texture;
} Stock;
static inline V response(V x,V y,float d){
    if(!d)return y;
    if(d==-1)return x;
    return mix(y,x,-d);
}
static inline float master(float x,const Segment *s,int n,float d){
    float v=curve(x,s,n);
    return !d?v:d==-1?x:v+(v-x)*d;
}
static void exposure(Tile t,float ev){
    float k=exp2f(ev);
    if(k!=1)for(int i=0;i<t.n;i++)t.p[i]=gains(t.p[i],(V){k,k,k});
    mark(t,0,NULL);
}

#include "ODDStyles.inc"
#include "ODDField.inc"

int odd_margin(int style){
    return style>=0 && style<12 ? margins[style] : -1;
}
static uint8_t byte(float x){return (uint8_t)nearbyintf(limit(x,0,1)*255);}
int odd_trace(int style,const float *table,int count,const float *p,int np,
              const float *src,uint8_t *out,int w,int h,int x0,int y0,int W,int H,float *trace,uint8_t *outMasks){
    if(!p || !src || !out || (np!=13 && np!=52 && np!=64 && np!=96 && np!=96+FIELD_SIZE) || odd_margin(style)<0)return 0;
    if(w<1 || h<1 || (int64_t)w*h>4194304 || x0<0 || y0<0 || W<w || H<h || x0>W-w || y0>H-h)return 0;
    if((style==5 || style==7 || style==9 || style==11) && (!table || count!=33*33*33*3))return 0;
    for(int i=0;i<np;i++)if(!isfinite(p[i]))return 0;
    const float *atlas=np==96+FIELD_SIZE?p+96:NULL;
    float recipe[96]={0};
    memcpy(recipe,p,(np<96?np:96)*sizeof(float));
    if((recipe[95]!=0 && recipe[95]!=1) || (!atlas && np>=96 && memcmp(recipe+64,(float[25]){0},25*sizeof(float))))return 0;
    p=recipe;
    if(p[58]!=0 && p[58]!=1)return 0;
    int n=w*h,ok=1;
    float *a=malloc(sizeof(float)*n*7);
    V *pixels=malloc(sizeof(V)*n);
    Mask *masks=malloc(sizeof(Mask)*n);
    if(!a || !pixels || !masks){free(a);free(pixels);free(masks);return 0;}
    Tile t={w,h,n,pixels,masks,a,a+n,a+2*n,a+3*n,a+4*n,a+5*n,a+6*n,trace,NULL,outMasks};
    if(trace){
        trace[0]=0;t.prev=calloc(n,sizeof(V));
        if(!t.prev){free(masks);free(pixels);free(a);return 0;}
    }
    for(int i=0;i<n;i++){
        V x=readCube(src+4*i),q=toLab(x);
        t.mask[i]=(Mask){q.x,hypotf(q.y,q.z),hue(x),1000.f*(y0+i/w+.5f)/H,0};
        t.p[i]=x;
    }
    mark(t,0,NULL);
    if(np>=52 && !p[58])exposure(t,p[13]);
    int lab=layers(t,style,table,p);
    if(np>=52){
        if(lab)convert(t,0);
        for(int i=0;i<n;i++){
            V q=t.p[i];
            q.x+=p[24]*q.x*(1-q.x); q.y+=p[25]*q.y*(1-q.y);q.z+=p[26]*q.z*(1-q.z);
            t.p[i]=q;
        }
        mark(t,0,NULL);
        for(int i=0;i<n;i++)t.p[i]=hueEdit(t.p[i],p+28,np>=96);
        mark(t,0,NULL);
        convert(t,1);
        for(int i=0;i<n;i++)t.p[i].x=p[15]+(t.p[i].x-p[15])*expf(p[14]);
        mark(t,1,NULL);
        // Piecewise linear partition of unity at 0/15/50/85/100 L*.
        // Evaluate every weight in the same pre-curve domain. The solver
        // orders the output knots; the renderer never scales a request.
        for(int i=0;i<n;i++){
            float l=t.l[i]=t.p[i].x;
            t.p[i].x+=p[16]*limit((15-l)/15,0,1)+p[17]*limit((l-85)/15,0,1);
        }
        mark(t,1,NULL);
        const float knots[5]={0,15,50,85,100};
        for(int j=1;j<=3;j++){
            for(int i=0;i<n;i++){
                float u=(t.l[i]-knots[j-1])/(knots[j]-knots[j-1]);
                float v=(knots[j+1]-t.l[i])/(knots[j+1]-knots[j]);
                t.p[i].x+=p[j]*fmaxf(0,fminf(u,v));
            }
            mark(t,1,NULL);
        }
        for(int i=0;i<n;i++){
            V q=density(t.p[i],1+p[4]/100);
            t.p[i]=q;
        }
        mark(t,1,NULL);
        for(int i=0;i<n;i++){
            float k=ramp(t.p[i].x,55,0);
            t.p[i].y+=p[5]+p[22]*k;
            t.p[i].z+=p[6]+p[23]*k;
        }
        mark(t,1,NULL);
        for(int i=0;i<n;i++){
            float k=spot(i,w,x0,y0,W,H,p);
            t.weight[i]=k;
            V q=density(t.p[i],1+k*p[19]/100);
            q.x+=p[61]*(q.x-p[15])*k;
            q.x+=p[7]*k+p[18]*(1-k);
            q.y+=p[20]*k;q.z+=p[21]*k;t.p[i]=q;
        }
        mark(t,1,t.weight);
        if(np>=96 && p[95])local23(t,p,atlas,x0,y0,W,H);
        if(p[12])detail(t,1,3,9,5,p[12]/100,NULL);
        mark(t,1,NULL);
        if(np>=96 && !p[95])local23(t,p,atlas,x0,y0,W,H);
        convert(t,0);lab=0;
        if(p[27])for(int i=0;i<n;i++)t.p[i]=np>=96?printSDR(t.p[i]):display(t.p[i]);
        mark(t,0,NULL);
    }else{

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
    }
    if(lab)convert(t,0);
    for(int i=0;i<n;i++){
        V v=t.p[i];
        if(!isfinite(v.x)||!isfinite(v.y)||!isfinite(v.z)){ok=0;break;}
        out[4*i]=byte(v.x);out[4*i+1]=byte(v.y);out[4*i+2]=byte(v.z);out[4*i+3]=255;
    }
    free(t.prev);free(masks);free(pixels);free(a);
    return ok;
}

int odd_print(int style,const float *table,int count,const float *p,int np,
              const float *src,uint8_t *out,int w,int h,int x0,int y0,int W,int H){
    return odd_trace(style,table,count,p,np,src,out,w,h,x0,y0,W,H,NULL,NULL);
}
#include "ODDFeedback.inc"
#include "ODDIntent.inc"
#include "ODDJoint.inc"
#include "ODDBlind.inc"
#include "PT026.inc"

// PT026-AREA. Exact pixel footprint intersections on a common integer grid.
// A Float32 thumbnail of a 48MP frame needs no intermediate full-frame array.
int pt26_area(const float *tile,int w,int h,int x,int y,int W,int H,
              double *sum,int tw,int th) {
    if (!tile || !sum || w<1 || h<1 || x<0 || y<0 || W<w || H<h ||
        x>W-w || y>H-h || W>65500 || H>65500 || tw<1 || th<1 ||
        tw>W || th>H || tw>448 || th>448 || w>INT32_MAX/4/h) return 0;
    for (int j=0;j<h;j++) {
        int top=(y+j)*th, bottom=top+th;
        for (int i=0;i<w;i++) {
            const float *src=tile+4*(j*w+i);
            if (src[3]!=1 || !isfinite(src[0]) || !isfinite(src[1]) || !isfinite(src[2])) return 0;
            int left=(x+i)*tw, right=left+tw;
            for (int r=top/H;r*H<bottom;r++) {
                int dy=(bottom<(r+1)*H ? bottom:(r+1)*H) - (top>r*H ? top:r*H);
                for (int c=left/W;c*W<right;c++) {
                    int dx=(right<(c+1)*W ? right:(c+1)*W) - (left>c*W ? left:c*W);
                    double *p=sum+4*(r*tw+c), weight=dx*dy;
                    for (int k=0;k<4;k++) p[k]+=weight*src[k];
                }
            }
        }
    }
    return 1;
}
