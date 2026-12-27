// PT023-FIELD. Static scene evidence in original, upright camera coordinates.
// Channel 0 is an actual person probability map where available, otherwise
// attention supported by structure. 1..4 describe light/material, not objects.
enum { GRID=96, NC=6, FIELD_SIZE=GRID*GRID*NC };
static int finiteVector(const float *v,int n){
    for(int i=0;i<n;i++)if(!isfinite(v[i]))return 0;
    return 1;
}
static float sample96(const float *image,int w,int h,int ch,float x,float y){
    float u=limit(x*w-.5f,0,w-1),v=limit(y*h-.5f,0,h-1);
    int l=(int)u,t=(int)v,r=l+1<w?l+1:l,b=t+1<h?t+1:t;
    float a=image[(t*w+l)*ch],c=image[(b*w+l)*ch];
    a+=(u-l)*(image[(t*w+r)*ch]-a);
    c+=(u-l)*(image[(b*w+r)*ch]-c);
    return a+(c-a)*(v-t);
}
int odd_field(const float *src,int w,int h,const float *box,const float *person,const float *sal,float *atlas){
    if(!src||!box||!atlas||w<1||h<1||(int64_t)w*h>4194304)return 0;
    const int n=GRID*GRID;
    V *lab=malloc(n*sizeof(V));
    if(!lab)return 0;
    double mu=0,sqL=0,ma=0,mb=0,sa=0,sb=0,ed=0,salmax=0;
    for(int i=0;i<n;i++){
        float x=(i%GRID+.5f)/GRID,y=(i/GRID+.5f)/GRID;
        V c=toLab((V){sample96(src,w,h,4,x,y),sample96(src+1,w,h,4,x,y),sample96(src+2,w,h,4,x,y)});
        c.x=limit(c.x,0,100);
        if(!isfinite(c.y)||!isfinite(c.z)){free(lab);return 0;}
        lab[i]=c;
        mu+=c.x;sqL+=c.x*c.x;ma+=c.y;mb+=c.z;sa+=c.y*c.y;sb+=c.z*c.z;
        float salience=sal?sample96(sal,w,h,1,x,y):0;
        salmax=fmax(salmax,salience);
        atlas[NC*i]=person?limit(sample96(person,w,h,1,x,y),0,1):0;
        atlas[NC*i+1]=salience;
    }
    mu/=n;ma/=n;mb/=n;
    float sd=sqrtf(fmaxf(1,sqL/n-mu*mu)),cs=sqrtf(fmaxf(1,(sa+sb)/n-ma*ma-mb*mb));
    // Local RMS contrast (not a derivative of the provisional print).
    for(int i=0;i<n;i++){
        int px=i%GRID,py=i/GRID;
        float sum=0,sum2=0,count=0;
        for(int y=py-2;y<=py+2;y++)for(int x=px-2;x<=px+2;x++){
            if(y<0||y>=GRID||x<0||x>=GRID)continue;
            float l=lab[y*GRID+x].x;sum+=l;sum2+=l*l;count++;
        }
        float contrast=sqrtf(fmaxf(0,sum2/count-(sum/count)*(sum/count)));
        atlas[i*NC+2]=contrast;
        ed+=contrast;
    }
    ed=ed/n+1e-4;
    float p[12]={0};memcpy(p+8,box,4*sizeof(float));
    float mass=0;
    for(int i=0;i<n;i++)mass+=atlas[i*NC];
    for(int i=0;i<n;i++){
        V c=lab[i];
        float *d=atlas+i*NC;
        float detail=d[2]/(d[2]+ed);
        float bright=ramp(c.x,mu,mu+sd*1.4f);
        float colour=ramp(hypotf(c.y-ma,c.z-mb),0,cs*1.5f);
        float field=spot(i,GRID,0,0,GRID,GRID,p);
        float attention=salmax>0?sqrtf(limit(d[1]/salmax,0,1)):field;
        float subject=mass>GRID ? d[0] : (attention+field)*.5f*(1-bright)*(detail+colour+1)/3;
        // Fractional coverage. Bright smooth surfaces compete with, but
        // are not equivalent to, key light on coloured or textured objects.
        float emitter=bright*(1-subject);
        // Source texture redistributes non-emitting areas. Do not cut
        // a bright rim out of the luminous mask at a high-contrast edge.
        float key=ramp(c.x,mu-sd,mu+sd)*colour*(1-emitter)*(1-subject);
        float relief=detail*detail*(1-emitter)*(1-subject);
        d[0]=subject;d[1]=key;d[2]=emitter;d[3]=relief;
        d[4]=(1-subject)*(1-key)*(1-emitter)*(1-relief);d[5]=c.x/100;
    }
    // Edge-aware neighbourhood support reduces spurious halos where
    // strong spatial derivatives meet featureless fields. Reuse lab.x.
    for(int j=0;j<5;j++){
        for(int i=0;i<n;i++){
            int px=i%GRID,py=i/GRID;
            float num=0,den=0;
            for(int y=py-3;y<=py+3;y++)for(int x=px-3;x<=px+3;x++){
                if(y<0||y>=GRID||x<0||x>=GRID)continue;
                int b=y*GRID+x;
                float diff=(atlas[i*NC+5]-atlas[b*NC+5])*100/sd;
                float wt=(4-abs(py-y))*(4-abs(px-x))/(1+diff*diff);
                den+=wt;num+=wt*atlas[b*NC+j];
            }
            lab[i].x=num/den;
        }
        for(int i=0;i<n;i++)atlas[i*NC+j]=lab[i].x;
    }
    free(lab);
    for(int i=0;i<FIELD_SIZE;i++)atlas[i]=nearbyintf(255*limit(atlas[i],0,1));
    return finiteVector(atlas,FIELD_SIZE);
}
// Edge-aware joint bilinear upsampling. Always use the unedited luminance
// guide and global coordinates, even in a cropped, rotated or replayed tile.
static inline void weights23(const float *atlas,float x,float y,float l,float *r){
    float u=limit(x*GRID-.5f,0,GRID-1),v=limit(y*GRID-.5f,0,GRID-1);
    int left=(int)u,top=(int)v;
    float t=u-left,s=v-top;
    const float *a=atlas+NC*(top*GRID+left);
    int right=left<GRID-1?NC:0,down=top<GRID-1?GRID*NC:0;
    const float *ptr[4]={a,a+right,a+down,a+down+right};
    float w[4]={(1-t)*(1-s),t*(1-s),(1-t)*s,t*s},sum=0;
    for(int j=0;j<4;j++){
        float d=(ptr[j][5]-l*2.55f)/16;
        w[j]/=1+d*d;sum+=w[j];
    }
    for(int j=0;j<5;j++)
        r[j]=(w[0]*ptr[0][j]+w[1]*ptr[1][j]+w[2]*ptr[2][j]+w[3]*ptr[3][j])/(sum*255);
}
static inline V zonePixel(V q,const float *z,float k,float pivot){
    q.x+=(z[0]+z[4]*(q.x-pivot))*k;
    q.y+=(z[1]+z[3]*q.y*.01f)*k;
    q.z+=(z[2]+z[3]*q.z*.01f)*k;
    return q;
}
static void local23(Tile t,const float *p,const float *map,int x,int y,int W,int H){
    int active=0;
    for(int j=64;j<89;j++)active|=p[j]!=0;
    if(!active&&!t.trace)return;
    // When tracing, retain the per-operation masks. In a finished print
    // compute the five weights once per pixel. Both paths use the same order.
    for(int pass=0;pass<(t.trace?5:1);pass++){
        for(int i=0;i<t.n;i++){
            float r[5]={0};
            if(map)weights23(map,(x+i%t.w+.5f)/W,(y+i/t.w+.5f)/H,t.mask[i].L,r);
            if(t.trace)t.weight[i]=r[pass];
            V q=t.p[i];
            for(int j=pass;j<(t.trace?pass+1:5);j++)q=zonePixel(q,p+64+5*j,r[j],p[15]);
            t.p[i]=q;
        }
        mark(t,1,t.weight);
    }
}
