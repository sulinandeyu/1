// PT026. Shared translation unit with ODDPrint for Lab, blend laws and
// self-guided base. No catalogue, references, labels or per-image overrides.
#pragma once
#include "PT026.h"
#ifndef PT26_TICK
#define PT26_TICK(i) ((void)0)
#endif
typedef struct {
    const Segment *curve; int nc;
    const Segment *a,*b; int ng;
    const Segment *h,*s,*l; int nw;
    float radius,epsilon,grain;
} Plate26;
#include "Plates26.inc"

// PT025 uses endpoint tangents outside the spline support.
static float spline26(float x,const Segment *s,int n){
    if(x<s->x)return s->d+s->c*(x-s->x);
    Segment k=s[n-1];
    if(x>k.end){
        float t=k.end-k.x;
        return k.d+t*(k.c+t*(k.b+t*k.a))+(x-k.end)*(k.c+t*(2*k.b+3*t*k.a));
    }
    return curve(x,s,n);
}
static float zone26(float h,float center,float in,float out){
    float d=fabsf(h-center);
    return ramp(fminf(d,360-d),out,in);
}
static void rotate26(V *q,float degrees,float factor){
    float t=degrees*.01745329252f,c=cosf(t)*factor,s=sinf(t)*factor,a=q->y;
    q->y=c*a-s*q->z;q->z=s*a+c*q->z;
}
static float ev26(float l,float ev){
    return ev==0?l:116*fLab(iLab((l+16)/116)*exp2f(ev))-16;
}
static void wheel26(V *q,const Plate26 *t,float h,float c){
    rotate26(q,spline26(h,t->h,t->nw),spline26(h,t->s,t->nw));
    q->x+=spline26(h,t->l,t->nw)*c*.01f;
}
static void grade26(V *q,const Plate26 *t){
    q->y+=spline26(q->x,t->a,t->ng);
    q->z+=spline26(q->x,t->b,t->ng);
}
// PT025-MAP-02: elastic projection of linear RGB, only for out-of-gamut pixels.
static V project26(V q){
    float f=(limit(q.x,0,100)+16)/116,x=iLab(f+q.y/500),y=iLab(f),z=iLab(f-q.z/200);
    float r=3.080399f*x-1.5373832f*y-.5430159f*z;
    float g=-.92122334f*x+1.8759675f*y+.04525585f*z;
    float b=.05287394f*x-.20397697f*y+1.151103f*z;
    if(r<0||g<0||b<0||r>1||g>1||b>1){
        const float wr=.21263901f,wg=.71516868f,wb=.07219232f;
        float slack=.2f*sqrtf(fmaxf(0,y));
        float low=fminf(0,fminf(-r/wr,fminf(-g/wg,-b/wb)));
        float high=fmaxf(0,fmaxf((1-r)/wr,fmaxf((1-g)/wg,(1-b)/wb)));
        for(int i=0;i<27;i++){
            float u=(low+high)*.5f;
            float v=wr*limit(r+u*wr,0,1)+wg*limit(g+u*wg,0,1)+wb*limit(b+u*wb,0,1);
            if(v+u*slack>y)high=u;else low=u;
        }
        float shift=(low+high)*.5f;
        r=limit(r+shift*wr,0,1);g=limit(g+shift*wg,0,1);b=limit(b+shift*wb,0,1);
    }
    return (V){encode(r),encode(g),encode(b)};
}
static int radius26(int style,int W,int H){
    return (int)fmaxf(1,nearbyintf(plates26[style].radius*fmaxf(W,H)));
}
int pt26_margin(const float *p,int W,int H){
    return p&&p[0]>=0&&p[0]<=3?2*radius26((int)p[0],W,H):0;
}

static float ink26(int style,float l,float c,float a,float b){
    switch(style){
        case 0:return ramp(l,a,b);
        case 1:return ramp(l,a,b)*ramp(c,45,8);
        case 2:return ramp(l,0,14)*ramp(l,a,b);
        default:return ramp(l,6,35)*ramp(l,a,b);
    }
}
static const float setup26[4][4]={{1,0,84,55},{.88f,0,99,76},{.24f,1,56,12},{.51f,0,84,48}};

// p[1]: 0 stock, 1 + exposure, 2 + light/colour, 3 + local,
// 4 + observed proof corrections. Selectors always use the original pixel.
static V pixel26(const float *p,V q,float h,float baseL){
    const int style=(int)p[0], stage=(int)p[1];
    const Plate26 *t=&plates26[style];
    float l=q.x,c=hypotf(q.y,q.z),detail=l-baseL;
    int active=stage>=2,local=stage>=3,final=stage>=4;
    const float *ink=active?p+3:setup26[style];
    int colorFirst=active&&p[9]>0;
    int inkFirst=active?p[10]>0:(style==0||style==2);
    if(stage){
        float gain=exp2f(p[2]),y=iLab((l+16)/116);
        float factor=gain/(1+(gain-1)*limit(y,0,1));
        q.x=116*fLab(y*factor)-16;
        q.y*=cbrtf(factor);q.z*=cbrtf(factor);
    }
    if(colorFirst)wheel26(&q,t,h,c);
    if(!inkFirst)q.x=spline26(q.x,t->curve,t->nc);
    float k=ink[0]*ink26(style,l,c,ink[2],ink[3]);
    q.x+=k*(100*paint(q.x*.01f,ink[1],SOFTLIGHT)-q.x);
    if(active){q.y+=k*p[7];q.z+=k*p[8];}
    if(inkFirst)q.x=spline26(q.x,t->curve,t->nc);
    if(style==0)q.x+=detail*t->grain*(active?ramp(l,7,34):1);
    if(style==0||style==2)grade26(&q,t);
    if(!colorFirst)wheel26(&q,t,h,c);
    if(style==1||style==3)grade26(&q,t);
    if(style!=0)q.x+=detail*t->grain;
    if(!active)return q;
    float blue=zone26(h,218,15,58),gold=zone26(h,66,15,44)*ramp(c,3,23);
    float red=zone26(h,10,9,24)*ramp(c,8,39);
    float warm=zone26(h,54,12,48),sat=ramp(c,2,16);
    float toe=ramp(q.x,0,12)*ramp(q.x,48,15),head=ramp(q.x,48,92);
    float mid=ramp(q.x,5,42)*ramp(q.x,96,52);
    q.x+=toe*p[11]+mid*p[12]+head*p[13];
    q.y+=p[14]+toe*p[16]+head*p[18]; q.z+=p[15]+toe*p[17]+head*p[19];
    rotate26(&q,gold*p[20]+sat*(blue*p[22]+warm*p[24])+red*p[26],
              expf(gold*p[21]+sat*(blue*p[23]+warm*p[25])+red*p[27]));
    if(local){
        float neutral=ramp(c,34,8);
        float plane=neutral*ramp(baseL,23,51)*ramp(baseL,96,76)*ramp(l,100,88);
        float dark=ramp(baseL,36,9)*ramp(l,0,9);
        float lit=ramp(baseL,34,78)*ramp(fabsf(detail),20,4);
        float accent=zone26(h,318,25,60)*ramp(c,5,24)*ramp(l,79,48);
        q.x=ev26(q.x,p[28]*plane+p[29]*dark+p[30]*lit+p[31]*gold+
                        p[32]*red*ramp(l,36,68)+p[33]*accent);
        q.x+=p[34]*detail*ramp(l,5,24)*ramp(l,95,54);
        q.z+=p[35]*lit*neutral;
        q.y+=p[36]*dark; q.z+=p[37]*dark;
        if(final){
            // Independent print corrections for coloured peaks, diffuse
            // shadows and small reflected highlights. No whole-image mix.
            float spec=ramp(detail,2,16)*ramp(l,99,73);
            q.x=ev26(q.x,p[38]*red*ramp(l,36,68)+p[39]*dark+p[40]*spec);
            rotate26(&q,p[41]*gold,expf(p[42]*blue*sat+p[43]*gold));
            q.x+=detail*p[44]*ramp(l,9,30)*ramp(l,88,51);
            q.z+=p[45]*neutral*lit;
        }
    }
    return q;
}

int pt26_print(const float *p,const float *rgba,uint8_t *out,int w,int h,int x,int y,int W,int H){
    if(!p||!rgba||!out||w<1||h<1||W<w||H<h||x<0||y<0||x>W-w||y>H-h||
       w>INT32_MAX/4/h || W>1000000||H>1000000)return 0;
    for(int i=0;i<PT26_COUNT;i++)if(!isfinite(p[i]))return 0;
    if(p[0]<0||p[0]>3||p[0]!=truncf(p[0])||p[1]<0||p[1]>4||p[1]!=truncf(p[1])||(p[1]>=2&&p[5]==p[6]))return 0;
    int n=w*h;
    float *mem=malloc((size_t)n*8*sizeof(float)); if(!mem)return 0;
    PT26_TICK(0);
    V *lab=(V*)mem;
    Tile t={0}; t.w=w;t.h=h;t.n=n;t.l=mem+3*n;t.mean=mem+4*n;
    t.variance=mem+5*n;t.scratch=mem+6*n;t.fine=mem+7*n;
    for(int i=0;i<n;i++){
        const float *a=rgba+4*i;
        if(!(a[3]==1&&isfinite(a[0])&&isfinite(a[1])&&isfinite(a[2]))){free(mem);return 0;}
        lab[i]=toLab(readCube(a));t.l[i]=lab[i].x;
    }
    const Plate26 *plate=&plates26[(int)p[0]];
    PT26_TICK(1);
    smooth(t,t.fine,radius26((int)p[0],W,H),plate->epsilon);
    PT26_TICK(2);
    for(int i=0;i<n;i++){
        V v=pixel26(p,lab[i],hue(readCube(rgba+4*i)),t.fine[i]);
        if(!isfinite(v.x)||!isfinite(v.y)||!isfinite(v.z)){free(mem);return 0;}
        V rgb=project26(v);
        out[4*i]=(uint8_t)nearbyintf(limit(rgb.x*255,0,255));
        out[4*i+1]=(uint8_t)nearbyintf(limit(rgb.y*255,0,255));
        out[4*i+2]=(uint8_t)nearbyintf(limit(rgb.z*255,0,255));
        out[4*i+3]=255;
    }
    PT26_TICK(3);
    free(mem);return 1;
}

// PT026-PLAN. Statistics of the source, the four actual proofs, and the
// local pass. All colour masks are measured ranges, not object detections.
typedef struct {double sum,weight;} Mean26;
static void add26(Mean26 *m,float x,float w){m->sum+=x*w;m->weight+=w;}
static float avg26(Mean26 m){return m.weight>0?(float)(m.sum/m.weight):0;}
static float quant26(const int *hist,int n,float f){
    int goal=(int)(f*(n-1)),s=0;
    for(int i=0;i<=500;i++){s+=hist[i];if(s>goal)return i*.2f;}
    return 100;
}
static V proof26(const uint8_t *b){
    return (V){b[0]/255.f,b[1]/255.f,b[2]/255.f};
}
static float chroma26(V q){return hypotf(q.y,q.z);}
static float safe26(float x,float y){return x/(y+1.e-6f);}
static float arc26(float x){return x>180?x-360:(x< -180?x+360:x);}

static int solve26(const float *src,int w,int h,float *p,uint8_t *buf,V *a){
    int n=w*h,lHist[501]={0},cHist[501]={0};
    double energy=0,occ=0,l=0,l2=0,sh=0,plates=0,redArea=0;
    Mean26 mass[6]={{0}},emission={0},illA={0},illB={0},blue={0},gold={0};
    const float centers[]={315,72,21,218,125,8},spans[]={40,32,24,52,38,14};
    for(int i=0;i<n;i++){
        V rgb=readCube(src+4*i);
        if(src[4*i+3]!=1||!isfinite(rgb.x)||!isfinite(rgb.y)||!isfinite(rgb.z))return 0;
        a[i]=toLab(rgb);
        float y=a[i].x,c=chroma26(a[i]),u=hue(rgb);
        if(c<.0001f)c=0; // D65 round-off on exact greys
        if(!isfinite(y)||!isfinite(c))return 0;
        lHist[(int)limit(y*5+.5f,0,500)]++;cHist[(int)limit(c*5+.5f,0,500)]++;
        if(i%w){
            energy+=ramp(fabsf(y-a[i-1].x),1,7)*ramp(y,50,18);
            occ+=ramp(y,42,9);
        }
        l+=y;l2+=y*y;sh+=ramp(y,42,9);
        for(int j=0;j<6;j++)add26(&mass[j],zone26(u,centers[j],spans[j]*.45f,spans[j]*1.6f),c);
        add26(&emission,c,ramp(y,48,80));add26(&blue,zone26(u,218,14,70),c);
        add26(&gold,zone26(u,66,15,54),c);
        float lit=ramp(y,34,76),ill=lit*ramp(c,26,5)*ramp(y,100,92);
        add26(&illA,a[i].y,ill);add26(&illB,a[i].z,ill);
        plates+=lit;redArea+=zone26(u,10,9,24)*ramp(c,18,60);
    }
    float mean=(float)(l/n),sd=sqrtf(fmaxf(0,(float)(l2/n-l*l/n/n)));
    float dense=quant26(cHist,n,.90f),fog=safe26(sd,sd+dense);
    float warm=avg26(gold),cold=avg26(blue),shadow=(float)(sh/n),lit=(float)(plates/n);
    float w90=quant26(lHist,n,.90f),w98=quant26(lHist,n,.98f),w75=quant26(lHist,n,.75f);
    float cyan=avg26(mass[3]),yellow=avg26(mass[1]),orange=avg26(mass[2]);
    float affinity[]={fog*(fog+avg26(mass[0])),yellow*(1-fog)*mean*.04f,
          shadow*(1+safe26(avg26(emission),dense+avg26(emission)))+cyan*(1-fog),orange*(1-fog)*(1+lit*2)};
    p[46]=mean;p[47]=sd;p[48]=dense;p[49]=shadow;p[50]=lit;
    p[51]=w75;p[52]=w90;p[53]=w98;p[54]=warm;p[55]=cold;p[56]=avg26(illA);p[57]=avg26(illB);
    // Compare actual print response where source textures exist. A deep field
    // is acceptable. Many originally distinct edges piling up at endpoints
    // or the loss of a narrow accent's hue are separate observations.
    int best=0;
    for(int j=0;j<4;j++){
        p[0]=j;p[1]=0;
        PT26_TICK(4);
        if(!pt26_print(p,src,buf,w,h,0,0,w,h))return 0;
        PT26_TICK(5);
        Mean26 lost={0},inked={0};
        for(int i=1;i<n;i++)if(i%w){
            float dx=fabsf(a[i].x-a[i-1].x);
            V v=proof26(buf+4*i);
            int lo=fminf(v.x,fminf(v.y,v.z))<.004f,hi=fmaxf(v.x,fmaxf(v.y,v.z))>.996f;
            float d=0;
            for(int c=0;c<3;c++)d+=abs(buf[4*i+c]-buf[4*i+c-4]);
            add26(&lost,ramp(d,6,0),ramp(dx,1,8));
            add26(&inked,lo+hi,ramp(chroma26(a[i]),7,40));
        }
        p[58+j]=affinity[j];p[62+j]=avg26(lost);p[66+j]=avg26(inked);
        p[70+j]=affinity[j]/(1+p[62+j]+p[66+j]);
        if(p[70+j]>p[70+best])best=j;
    }
    p[0]=best;
    PT26_TICK(4);
    if(best!=3&&!pt26_print(p,src,buf,w,h,0,0,w,h))return 0;
    PT26_TICK(5);
    memset(lHist,0,sizeof lHist);memset(cHist,0,sizeof cHist);
    Mean26 crest={0},goldOffset={0},planes={0},goldL={0},spots={0},neutral={0};
    double black=0,coverage=0;
    for(int i=0;i<n;i++){
        V v=proof26(buf+4*i),q=toLab(v);
        float y=a[i].x,c=chroma26(a[i]),u=hue(readCube(src+4*i));
        float g=zone26(u,66,15,54),plane=ramp(c,30,7)*ramp(y,24,60)*ramp(y,100,77);
        lHist[(int)limit(q.x*5+.5f,0,500)]++;cHist[(int)limit(chroma26(q)*5+.5f,0,500)]++;
        black+=ramp(q.x,32,5);coverage+=plane;
        add26(&crest,ramp(v.x,237.f/255,1),zone26(u,10,9,26)*ramp(c,12,42)*ramp(y,42,66));
        add26(&goldOffset,arc26(hue(v)-43),g*c);
        add26(&planes,q.x,plane);add26(&goldL,q.x,g*c);
        add26(&neutral,q.x,ramp(y,14,31)*ramp(y,70,45)*ramp(c,23,8));
        if(i%w)add26(&spots,q.x-y,ramp(y-a[i-1].x,5,25));
    }
    const float quantiles[]={.02f,.1f,.25f,.5f,.75f,.9f,.98f};
    for(int j=0;j<7;j++)p[74+j]=quant26(lHist,n,quantiles[j]);
    float d=quant26(cHist,n,.90f),s=(float)(black/n),mid=p[77],p75=p[78];
    float iqr=p75-p[76],planeGap=avg26(planes)-avg26(goldL),relief=avg26(spots);
    p[81]=d;p[82]=s;p[83]=avg26(crest);p[84]=avg26(goldOffset);p[85]=planeGap;p[86]=relief;
    float lightGap=avg26(goldL)-avg26(neutral);
    p[87]=lightGap;p[88]=(float)(redArea/n);p[89]=(float)(coverage/n);

    // PT026-INK. Estimate diffuse light separately from sparse highlights.
    // EV moves an underexposed upper quartile towards the light carried
    // by its own upper tail. Bright broad areas supply the reverse sign.
    float substance=(float)(energy/(occ+1));
    float thin=shadow*shadow*(1-lit)*sqrtf(substance);
    float emit=shadow*shadow*lit;
    // Broad, flat emitters have high upper-tail occupancy and little
    // chromatic variation near white. Sparse point lights require a
    // different shoulder from continuous diffuse colour.
    float shine=shadow*(w90-w75)/fmaxf(1,sd);
    float reflected=safe26(w75,w98)*safe26(mean,w75);
    float extra=safe26(w98-w90,w98);

    float room=log2f((.01f+iLab((w98+16)/116))/(.01f+iLab((w75+16)/116)));
    float deficit=log2f((100+16)/(w90+16))*3;
    p[2]=thin*(deficit+room*extra+room*shadow*(1-lit))-lit*lit*room*extra;
    float lightWell=safe26(w98-w75,w98);
    float luminous=shadow*cold*(1-lit);
    float halftone=safe26(d,iqr+d);
    float lightField=ramp(w75,26,76)*ramp(dense,45,15);
    for(int i=0;i<4;i++)p[3+i]=setup26[best][i];
    float stockToe=s*safe26(p[76],p75+mid);
    float lightStock=best==2;
    p[3]*=1+(lightStock?thin:lit*stockToe)-(!lightStock?thin:lit)*s;
    p[5]+= (100-p[5])*lit*(1-s);
    p[6]+= (p[5]-p[6])*stockToe;
    p[4]+=best==1?s*lightWell:(best==2?-cold*lit:0);
    p[7]=-avg26(illA)*s*lit;
    p[8]=(cold-warm)*s-avg26(illB)*s*lit;
    p[9]=(p[66+best]>p[62+best]+lit&&d>iqr);
    p[10]=best==0||best==2||thin>lit;
    p[11]=thin*(p75-mid)+stockToe*(mid-p[75]);
    p[12]=(thin-lit*s)*(w90-w75)*s;
    p[13]=lit*(w98-w90)*(1-s)-lit*(p[80]-p[79]);
    float illum=(float)(illB.weight/(illB.weight+n*lit+1e-5))*safe26(mean,w98);
    p[14]=-illum*avg26(illA);p[15]=-illum*avg26(illB);
    p[16]=-warm*shadow;p[17]=-(warm-cold)*s*3;
    p[18]=cold*lit;p[19]=cold*lit*3;
    p[23]=-cold*safe26(d,iqr+d)*p[66+best];
    p[27]=-avg26(crest)*orange;
    if(best==0){
        p[5]=100;p[6]=p75<100?p75:99;
        p[13]-=lit*(p[80]-p[79]+iqr)*reflected;
        p[33]=s*(p75-mid)/18;p[12]-=s*(p75-mid)*warm;
        p[17]+=warm*s*3;

        p[34]=safe26(iqr,fabsf(relief)+iqr)-plates26[0].grain;
    }else if(best==1){
        p[20]=-avg26(goldOffset)-warm*6;p[21]=-lit*s;
        p[31]=-safe26(warm*iqr,p75)*lit;
        float relative=lit*safe26(avg26(planes),avg26(goldL)+avg26(planes));
        p[28]=-relative*(warm*iqr-planeGap)*lit/5;
        p[12]+=s*lightWell*iqr;
        p[17]+=s*warm*4;
        p[11]+=s*lightWell*(p75-mid);
        p[21]-=halftone*warm*warm*safe26(d,100);
        p[17]+=warm*2;
        p[35]=warm*lightField;
        p[8]+=s*warm*4;
        p[34]=-(1-s)*lit*warm*plates26[best].grain;
    }else if(best==2){
        p[17]+=cold*4-warm*4;p[19]-=cold*4;
        p[8]+=s*(cold-warm)*3;
        p[12]-=safe26(warm*mid*lit,s+lit+1)+warm*shadow*mid*(1-thin);
        p[19]-=cold*shine*6;
        p[15]+=thin*warm*d;
        p[30]=-cold*shadow*room;
        p[23]-=luminous;
        p[37]+=s*cold*relief;
        p[36]+=cold*shadow*5;
        p[22]=cold*12*(1-2*shadow);p[23]-=cold*shadow;
        p[24]=-warm*11;p[25]=thin*warm;
        p[29]=luminous*(2+iqr/11)+thin*lightWell;
        p[34]=s*(1-cold)-luminous;
        p[35]=-cold*relief*shadow-s*avg26(illB);
        p[13]-=cold*emit*100*safe26(p75,mid+p75)*2+cold*shine*iqr*shadow;
    }else{
        p[26]=-s*7-sqrtf(p[88])*10;
        p[21]=-warm*halftone;
        p[25]=lit*lightWell;
        p[12]+=lightGap*shadow*lit;
        p[34]=-lightField*shadow*(1+lit);
        // Narrow chroma under broad light favours moving ink onto the
        // low mid-tones instead of carving the light-facing plane.
        p[6]-=lightField*lightGap*lit;
        p[12]+=lightField*lightGap*lit;
        p[18]-=lightField*cold*lightGap;
        p[30]=-lightField*cold*warm*2;
        p[16]+=warm*lightField*3;
        p[17]+=lightField*warm*6;
        p[23]-=cold*halftone;
        p[27]-=log1pf(d*s/100);
        p[20]=-4*warm;
        p[32]=-1.2f*avg26(crest);
        p[28]=-(cold+warm)*lit-safe26(lightGap*warm,p75)-cold*lightField*warm*safe26(lightGap,sd);
        p[29]=(cold*lightGap+(iqr-d)*s)*shadow/18;
        p[34]+=s*warm;
    }
    p[1]=3;
    PT26_TICK(6);
    if(!pt26_print(p,src,buf,w,h,0,0,w,h))return 0;
    PT26_TICK(7);
    Mean26 sparks={0},shadowLoss={0},red={0},offset={0},blueShift={0},edge={0},bluePeak={0},goldPeak={0};
    V prev={0};
    for(int i=0;i<n;i++){
        V v=proof26(buf+4*i),q=toLab(v);
        float y=a[i].x,c=chroma26(a[i]),u=hue(readCube(src+4*i));
        float g=zone26(u,66,15,44)*ramp(c,8,36);
        add26(&red,ramp(v.x,.95f,1),zone26(u,10,9,24)*ramp(c,22,59)*ramp(y,36,68));
        add26(&offset,arc26(hue(v)-43),g);
        add26(&blueShift,q.z,ramp(c,23,6)*ramp(y,44,79)*ramp(y,100,92));
        add26(&bluePeak,ramp(v.z,.97f,1),zone26(u,218,14,62)*ramp(c,14,42));
        add26(&goldPeak,ramp(v.x,.96f,1),g);
        if(i%w){
            float dy=y-a[i-1].x,dq=q.x-prev.x;
            add26(&shadowLoss,ramp(q.x,9,1)*ramp(fabsf(dq),3,0),ramp(fabsf(dy),2,10)*ramp(y,36,13));
            add26(&edge,dy*dq,ramp(fabsf(dy),2,9)*ramp(y,85,45));
            add26(&sparks,q.x-prev.x, ramp(dy,12,27)*ramp(y,99,78));
        }
        prev=q;
    }
    p[90]=avg26(shadowLoss);p[91]=avg26(sparks);p[92]=avg26(red);p[93]=avg26(blueShift);
    p[94]=avg26(bluePeak);p[95]=avg26(goldPeak);
    p[38]=-p[92]*sqrtf(p[88])*orange;
    p[39]=p[90]*(room+s)*sqrtf(substance);
    p[40]=safe26(p75-mid-p[91],iqr+fabsf(p[91]))*s;
    if(best==0)p[40]=safe26(p[79]-p75-p[91],iqr+fabsf(p[91]))*s;
    p[41]=best==1?-warm*avg26(offset):0;
    p[42]=-cold*p[94]*s;p[43]=-warm*p[95]*s;
    p[44]=safe26(s*(p75-mid)-sqrtf(fabsf(avg26(edge))),iqr+sqrtf(fabsf(avg26(edge))))*s;
    p[45]=-p[93]*illum;
    // Rescue dispersed chromatic accents on a dark field with positive light
    // only if their proof loses separation. Reflective accents differ from ink.
    if(best==1){
        p[43]+=s*lightWell;
        p[38]+=s*lightWell;
    }
    p[1]=4;
    return 1;
}
int pt26_plan(const float *rgba,int w,int h,float *p,int n){
    if(!rgba||!p||n<PT26_COUNT||w<1||h<1||w>4096||h>4096)return 0;
    memset(p,0,PT26_COUNT*sizeof(float));
    V *lab=malloc((size_t)w*h*sizeof(V));
    uint8_t *buffer=malloc((size_t)w*h*4);
    int ok=lab&&buffer&&solve26(rgba,w,h,p,buffer,lab);
    free(lab);free(buffer);
    for(int i=0;i<PT26_COUNT;i++)if(!isfinite(p[i]))return 0;
    return ok;
}
