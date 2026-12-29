// PT024-FIELD. Static scene evidence in original, upright camera coordinates.
// Channel 0 is a spatially verified silhouette where available, otherwise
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
        atlas[i*NC+3]=sum/count;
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
        // PT024-MATERIAL. A small reflected highlight or a transparent edge
        // must compete as structure even where L* is high. A broad source
        // may be coloured (e.g. blue screen) and may be the distraction.
        float broad=ramp(d[3],mu,mu+sd);
        float glint=bright*ramp(c.x-d[3],0,ed+d[2]);
        float texture=detail+glint*(1-detail);
        float diffuse=bright*broad*(1-glint);
        float subject=mass>GRID ? d[0] : (attention+field)*.5f*(1-diffuse)*(texture+colour+1)/3;
        float emitter=(diffuse+(1-diffuse)*bright*(1-glint)*(1-detail))*(1-subject);
        float key=ramp(c.x,mu-sd,mu+sd)*colour*(1-emitter)*(1-subject);
        float relief=texture*texture*(1-emitter)*(1-subject);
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

// PT024-IDENTITY · PP-HumanSeg or Vision is not sufficient evidence on its
// own. Verify each connected island against a human or face detection at
// the same position. An unrelated person cannot promote the bowl beside it.
int odd_identity(float *mask,int w,int h,const float *boxes,int count,float *stats){
    if(!mask||!stats||w<1||h<1||(int64_t)w*h>4194304||count<0||count>4096||
       (count&&(!boxes||!finiteVector(boxes,count*6)))||!finiteVector(mask,w*h))return 0;
    int n=w*h;
    uint8_t *tag=calloc(n,1);
    int *q=malloc(sizeof(int)*n);
    if(!tag||!q){free(tag);free(q);return 0;}
    memset(stats,0,6*sizeof(float));
    double before=0,after=0;
    for(int i=0;i<n;i++){
        before+=mask[i];
        if(mask[i]<.5f||tag[i])continue;
        int len=1;
        q[0]=i;tag[i]=1;
        for(int j=0;j<len;j++){
            int x=q[j]%w,y=q[j]/w;
            for(int yy=y-1;yy<=y+1;yy++)for(int xx=x-1;xx<=x+1;xx++){
                if(xx<0||xx>=w||yy<0||yy>=h)continue;
                int k=yy*w+xx;
                if(tag[k]||mask[k]<.5f)continue;
                q[len++]=k;tag[k]=1;
            }
        }
        stats[2]++;
        float body=0,face=0,other=0;
        for(int k=0;k<count;k++){
            const float *b=boxes+6*k;
            if(b[2]<=0||b[3]<=0||b[5]<=0)continue;
            float x1=limit(b[0],0,1)*w,y1=limit(b[1],0,1)*h;
            float x2=limit(b[0]+b[2],0,1)*w,y2=limit(b[1]+b[3],0,1)*h;
            int overlap=0;
            for(int j=0;j<len;j++){
                float x=q[j]%w+.5f,y=q[j]/w+.5f;
                overlap+=(x>=x1&&x<x2&&y>=y1&&y<y2);
            }
            if(overlap<2)continue;
            float area=(x2-x1)*(y2-y1);
            float iou=overlap/fmaxf(1,len+area-overlap);
            if(b[4]==2){
                if(overlap>=area*.5f)face=fmaxf(face,b[5]);
            }else if(b[4]==1){
                // An upper-body box may cover only part of a full silhouette.
                if(overlap>=area*.18f&&overlap>=len*.15f)body=fmaxf(body,b[5]*iou);
            }else other=fmaxf(other,b[5]*iou);
        }
        if(face>0||body>other){
            for(int j=0;j<len;j++)tag[q[j]]=2;
            stats[3]++;stats[4]+=(face>0);
        }else if(other>0)stats[5]++;
    }
    // Retain original alpha near verified boundaries. No rectangular
    // detector box is used as a photographic mask.
    for(int i=0;i<n;i++){
        int supported=tag[i]==2;
        if(!tag[i]&&mask[i]>0){
            int x=i%w,y=i/w;
            for(int yy=y-2;yy<=y+2;yy++)for(int xx=x-2;xx<=x+2;xx++)
                if(xx>=0&&xx<w&&yy>=0&&yy<h&&tag[yy*w+xx]==2)supported=1;
        }
        if(!supported)mask[i]=0;
        after+=mask[i];
    }
    stats[0]=before/n;stats[1]=after/n;
    free(q);free(tag);return 1;
}

// PT024-LIGHT. Photometric evidence only. Direction is the relative position
// of bright energy in the image, not a reconstructed physical light vector.
int odd_scene(const float *src,int w,int h,const float *atlas,float *f){
    if(!src||!atlas||!f||w<1||h<1||(int64_t)w*h>4194304||!finiteVector(atlas,FIELD_SIZE))return 0;
    double sums[32]={0},mass[6]={0};
    for(int i=0;i<w*h;i++){
        V rgb=readCube(src+4*i),q=toLab(rgb);
        float x=(i%w+.5f)/w,y=(i/w+.5f)/h,m[5];
        weights23(atlas,x,y,q.x,m);
        float peak=fmaxf(rgb.x,fmaxf(rgb.y,rgb.z)),floor=fminf(rgb.x,fminf(rgb.y,rgb.z));
        float power=fmaxf(0,decode(peak));
        float light=power*(m[1]+m[2]),dark=1-limit(q.x*.01f,0,1);
        float warm=fmaxf(0,q.z),cool=fmaxf(0,-q.z);
        float prev=i%w?toLab(readCube(src+4*i-4)).x:q.x;
        float up=i>=w?toLab(readCube(src+4*(i-w))).x:q.x;
        float grad=hypotf(q.x-prev,q.x-up);
        sums[0]+=light*x;sums[1]+=light*y;sums[2]+=light*q.y;sums[3]+=light*q.z;
        sums[4]+=m[4]*q.x;sums[5]+=m[4]*q.y;sums[6]+=m[4]*q.z;
        sums[7]+=warm*x;sums[8]+=warm*y;sums[9]+=cool*x;sums[10]+=cool*y;
        sums[11]+=m[0]*x;sums[12]+=m[0]*y;sums[13]+=m[0]*q.x;
        sums[14]+=m[2]*q.x;sums[15]+=m[2]*grad;
        sums[16]+=dark*grad;sums[17]+=(peak<=1.f/255);sums[18]+=(floor>=254.f/255);
        sums[19]+=(peak>=254.f/255&&floor<254.f/255);sums[20]+=m[3]*grad;
        sums[21]+=m[2]*(1-m[0])*power;sums[22]+=m[1]*grad;sums[23]+=dark;
        for(int j=0;j<5;j++)sums[24+j]+=m[j];
        sums[29]+=light;sums[30]+=warm;sums[31]+=cool;
        mass[0]+=light;mass[1]+=m[4];mass[2]+=warm;mass[3]+=cool;mass[4]+=m[0];mass[5]+=m[2];
    }
    for(int i=0;i<32;i++){
        double z=i<4?mass[0]:i<7?mass[1]:i<9?mass[2]:i<11?mass[3]:i<14?mass[4]:i<16?mass[5]:
                 i==16?sums[23]:i==20?sums[27]:i==22?sums[25]:w*h;
        f[i]=sums[i]/fmax(1.e-10,z);
    }
    return finiteVector(f,32);
}
