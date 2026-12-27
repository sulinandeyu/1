// PT021-METER. Perceptual D65 L* and C*, hue sectors in display sRGB.
// Measurements of lost structure only count resolved edges collapsing to
// a rail. A black object, an intentional silhouette or a large colour change
// is not by itself a rendering defect.
static float sq(float x){return x*x;}
static float balance(float x,float y){
    return (x-y)/(fabsf(x)+fabsf(y)+1e-6f);
}
static V getPixel(const float *a,const uint8_t *b,int i){
    if(!b)return readCube(a+4*i);
    return (V){b[4*i]/255.f,b[4*i+1]/255.f,b[4*i+2]/255.f};
}
static float max3(V v){return fmaxf(v.x,fmaxf(v.y,v.z));}
static float min3(V v){return fminf(v.x,fminf(v.y,v.z));}
static float span(V x,V y){return fmaxf(fabsf(x.x-y.x),fmaxf(fabsf(x.y-y.y),fabsf(x.z-y.z)));}
static int rail(float x,float y){return (x<=0&&y<=0)||(x>=1&&y>=1);}
int odd_measure(const float *src,const uint8_t *out,int w,int h,const float *box,float *v){
    if(!src || !v || !box || w<1 || h<1 || (int64_t)w*h>4194304)return 0;
    int n=w*h;
    memset(v,0,96*sizeof(float));
    double f[96]={0},hist[401]={0},lit=0,shade=0,lightMass=0,edges=0,gradients=0;
    float p[12]={0};memcpy(p+8,box,4*sizeof(float));
    for(int i=0;i<n;i++){
        V x=getPixel(src,out,i),q=toLab(x);
        if(!isfinite(q.x)||!isfinite(q.y)||!isfinite(q.z))return 0;
        float l=q.x,c=hypotf(q.y,q.z),u=limit(l/100,0,1);
        int px=i%w,py=i/w;
        float m=spot(i,w,0,0,w,h,p),hi=max3(x),lo=min3(x);
        float edge=0;
        for(int axis=0;axis<2;axis++){
            if(axis?!py:!px)continue;
            int j=i-(axis?w:1);
            V z=getPixel(src,out,j),a=readCube(src+4*i),b=readCube(src+4*j);
            float strength=span(x,z),d=span(a,b);
            edge+=strength*.5f;
            // A smooth ramp can span many levels even when no single
            // adjacent pair clears the quantisation noise floor. Count
            // only resolved spans that became a continuous rail, never
            // a silhouette interrupted by real interior structure.
            int offset=axis?py:px, stride=axis?w:1;
            if(offset>=8){
                double weight=span(a,readCube(src+4*(i-8*stride)));
                if(weight>2.f/255){
                    gradients+=weight;
                    int black=hi<=1.f/255,white=lo>=254.f/255;
                    for(int k=1;k<=8 && (black||white);k++){
                        V z0=getPixel(src,out,i-stride*k);
                        black=black && max3(z0)<=1.f/255;
                        white=white && min3(z0)>=254.f/255;
                    }
                    if(black||white)f[26]+=weight;
                }
            }
            if(d>2.f/255){
                edges+=d;
                if(strength<1.f/255){
                    if(hi<=1.f/255)f[23]+=d;
                    if(lo>=254.f/255)f[24]+=d;
                }
                if((rail(x.x,z.x)&&fabsf(a.x-b.x)>2.f/255)||
                   (rail(x.y,z.y)&&fabsf(a.y-b.y)>2.f/255)||
                   (rail(x.z,z.z)&&fabsf(a.z-b.z)>2.f/255))f[25]+=d;
            }
        }
        float warm=sq(u)*u,low=sq(1-u)*(1-u),texture=sqrtf(edge);
        hist[(int)nearbyintf(u*400)]++;
        f[5]+=l; f[6]+=l*l;f[7]+=c;f[8]+=edge;
        f[9]+=m*l;f[10]+=(1-m)*l;f[11]+=m*c;f[12]+=(1-m)*c;
        f[13]+=warm*q.y;f[14]+=warm*q.z;lit+=warm;
        f[15]+=low*q.y;f[16]+=low*q.z;shade+=low;
        f[17]+=u*((px+.5f)/w-.5f);f[18]+=u*((py+.5f)/h-.5f);
        f[19]+=warm*edge;f[20]+=low*edge;f[21]+=m*edge;
        f[22]+=warm*texture;
        f[28]+=m; f[29]+=texture*l;lightMass+=texture;
        f[30]+=hi>=1;
        float sat=hi-lo;
        if(sat>0){
            float H=hue(x);int k=sector(H);
            float t=ramp(H,centers[k],centers[k+1]);
            for(int j=0;j<2;j++){
                int band=(k+j)%8;
                double *s=f+32+8*band;
                float r=sat*(j?t:1-t);
                s[0]+=r;s[1]+=r*remainderf(H-centers[band],360);
                s[2]+=r*sat;s[3]+=r*l;s[4]+=r*(hi>=1||lo<=0);
                s[5]+=r*m;s[6]+=r*sat*sat;s[7]+=r*edge;
            }
            f[31]+=sat;
        }
    }
    double sum=0;
    int pos=0;
    float quantiles[]={.02f,.15f,.5f,.85f,.98f};
    for(int i=0;i<=400;i++){
        sum+=hist[i];
        while(pos<5 && sum>=quantiles[pos]*n) v[pos++]=i*.25f;
        if(hist[i])f[27]-=hist[i]*log2(hist[i]/n);
    }
    for(int i=5;i<32;i++)v[i]=f[i]/n;
    v[6]=sqrtf(fmaxf(0,v[6]-v[5]*v[5]));
    for(int i=9;i<=12;i++)v[i]=f[i]/fmax(1.e-12,i%2?f[28]:n-f[28]);
    if(!f[28]){v[9]=v[5];v[11]=v[7];}
    for(int j=13;j<=16;j++)v[j]=f[j]/fmax(1.e-12,j<15?lit:shade);
    v[19]=f[19]/fmax(1.e-12,lit);v[20]=f[20]/fmax(1.e-12,shade);
    v[21]=f[21]/fmax(1.e-12,f[28]);
    for(int j=23;j<=25;j++)v[j]=f[j]/fmax(1.e-12,edges);
    v[26]=f[26]/fmax(1.e-12,gradients);
    v[29]=lightMass>0?f[29]/lightMass:v[5];
    for(int j=32;j<96;j+=8){
        v[j]=f[j]/n;
        for(int k=1;k<8;k++)v[j+k]=f[j+k]/fmax(1.e-12,f[j]);
        v[j+6]=sqrtf(fmaxf(0,v[j+6]-sq(v[j+2])));
    }
    return 1;
}

// PT022-INTENT. Shape an exposure scale from the location of diffuse light,
// attention, reflective texture and shadow information in this particular A.
// The C response supplies toe/shoulder character, not the required brightness.
void odd_target(const float *a,const float *c,float *g){
    float width=a[4]-a[0], weighted=a[28]>0 ? (a[29]+a[9])*.5f : a[29];
    float diffuse=(a[1]+a[3])*.5f, gap=a[3]-a[1];
    float softness=(a[19]+a[20])/(a[8]+a[19]+a[20]+1.e-6f);
    float spatial=hypotf(a[17],a[18]);
    float key=(diffuse+weighted+a[5])/3;
    // Specular sources do not describe the diffuse white of a night scene.
    float glint=a[19]/(a[8]+a[19]+1e-6f);
    float flash=glint*(a[4]-a[3])/(width+1);
    key+=(a[2]-weighted)*flash;
    float space=sqrtf(fmaxf(0,width*gap));
    float lower=(a[1]-a[0])/(gap+1);
    float upper=(a[4]-a[3])/(gap+1);
    // PT022-INTENT. Express the response of the stock where it actually
    // produces subject modelling. A dense positive print can give a deep
    // key even with ample light. If shadows lose their structure or the
    // paper whites merge, those zones cannot define the light hierarchy.
    float scene=a[9]-a[10], print=c[9]-c[10];
    float subject= a[28]>0 ? (a[21]-a[8])/(a[21]+a[8]+1e-6f) : 0;
    // Bright fields can drown a textured or distinctly coloured subject.
    // Estimate relief from actual focus structure, not a rule that a
    // dark foreground must always become darker than its background.
    float carrier=a[28]>0 ? balance(a[11],a[12]) : 0;
    float modelling=subject-carrier*scene/(gap+1)+spatial*balance(a[19],a[20]);
    float depth=(a[29]-a[2])*(1-softness)+scene*modelling;
    float character=(c[2]-a[2])*(c[4]-c[0])/(1+width+c[4]-c[0]);
    float lost=c[23]+c[24]+c[26];
    key=limit(key+depth+character/(1+lost),0,100);
    g[0]=key;
    g[1]=sqrtf(fmaxf(0,key*(key-a[0])))*(1+lower)/(1+2*lower+softness);
    g[2]=sqrtf(fmaxf(0,(100-key)*(a[4]-key)))*(1+upper)/(1+2*upper+softness);
    g[2]*=1-flash;
    float relit=(c[3]-c[1]-gap)/(gap+width+1);
    g[1]=limit(g[1]*(1+relit+c[23]-flash),0,key);
    g[2]=limit(g[2]*(1+relit+c[24]+flash),0,100-key);
    g[3]=sqrtf(fmaxf(0,c[0]*(key-g[1])))*lower/(1+lower);
    g[4]=100-sqrtf(fmaxf(0,(100-c[4])*(100-key-g[2])))*upper/(1+upper);
    float split=a[9]-a[10];
    g[5]=split+gap*modelling+(print-scene)*subject;
    // Budget colour contrast between figure and environment only once.
    // Distinct chromatic material gets separation via light, not by
    // compounding global + local + sector saturation on the same subject.
    float dispersion=0;
    for(int j=32;j<96;j+=8)
        dispersion+=a[j]*a[j+6]/(a[31]+1e-6f);
    g[6]=fmaxf(0,c[7]*(1+dispersion-c[25])-a[28]*carrier*(a[11]-a[12]));
    g[7]=a[8]*sqrtf((space+1)/(gap+1));
    g[8]=a[20]/(a[8]+1.e-5f);
    g[9]=a[19]/(a[8]+1.e-5f);
    g[10]=a[28]>0 ? c[11]-c[12]+(subject-carrier)*(a[11]-a[12]) : 0;
    g[11]=hypotf(a[13]-a[15],a[14]-a[16])*(1-flash)
         +hypotf(c[13]-c[15],c[14]-c[16])*flash;
}
// Least-squares isotonic projection (pool adjacent violators).
// Already ordered values are returned unchanged, including ties.
static void orderedFive(float fitted[5]){
    int count[5]={0},n=0;
    float levels[5];
    for(int j=0;j<5;j++){
        levels[n]=fitted[j];count[n++]=1;
        while(n>1 && levels[n-1]<levels[n-2]){
            int left=n-2,right=n-1;
            levels[left]=(levels[left]*count[left]+levels[right]*count[right])/(count[left]+count[right]);
            count[left]+=count[right];n--;
        }
    }
    for(int i=0,j=0;i<n;i++)for(int k=0;k<count[i];k++)fitted[j++]=levels[i];
}

// A step is a physical re-exposure and a redistribution of the remaining
// errors, not a scale factor on the recipe. The second step uses D pixels.
void odd_step(const float *a,const float *c,const float *v,const float *g,
              const float *prior,float *p){
    memcpy(p,prior,52*sizeof(float));
    float mid=g[0]-v[2],low=g[0]-g[1]-v[1],high=g[0]+g[2]-v[3];
    float range=v[3]-v[1],wanted=g[1]+g[2];
    float mean=(low+mid+high)/3;
    // Local derivative of L* with respect to EV. Reserve the selective
    // residual for the print curve. PT022 models ink before this residual.
    float stops=mean*3/(.69314718f*(v[2]+16));
    float ev=stops/(2+fabsf(v[3]-v[2])/(fabsf(mid)+1));
    if(!prior[27])ev=stops*.5f;
    p[13]+=ev;p[27]=1;
    float exposure=ev*.69314718f*(v[2]+16)/3;
    p[15]=g[0];
    float logSlope=logf((wanted+1)/(range+1));
    // Fit a weighted line to the three residuals before applying independent
    // basis corrections. The same compression is not charged twice.
    float slope=logSlope*range/(range+wanted+1);
    p[14]+=slope;
    float r0=low-exposure-slope*(v[1]-g[0]);
    float r1=mid-exposure-slope*(v[2]-g[0]);
    float r2=high-exposure-slope*(v[3]-g[0]);
    float local=(g[5]-(v[9]-v[10]));
    if(p[10]>0 && p[11]>0){
        p[7]+=local*(1-a[28]);p[18]-=local*a[28];
        p[19]+=(g[10]-(v[11]-v[12]))*100/(1+v[11]+v[12]);
        p[20]+=(v[15]-v[13])*a[17]; p[21]+=(v[16]-v[14])*a[18];
    }
    // Solve residuals at measured quantiles, including the endpoints.
    // Avoid attributing an error to a control with no response in that zone.
    float z[5]={v[0],v[1],v[2],v[3],v[4]};
    float res[5]={g[3]-v[0],r0,r1,r2,g[4]-v[4]};
    int index[5]={16,1,2,3,17};
    float knots[5]={0,15,50,85,100},fitted[5];
    for(int k=0;k<5;k++){
        z[k]=v[k]+exposure*(v[k]+16)/(v[2]+16)+slope*(v[k]-g[0]);
        if(!k||k==4)res[k]-=z[k]-v[k];
    }
    for(int j=0;j<5;j++){
        float num=0,den=0;
        for(int k=0;k<5;k++){
            float u=j?(z[k]-knots[j-1])/(knots[j]-knots[j-1]):1;
            float t=j==4?1:(knots[j+1]-z[k])/(knots[j+1]-knots[j]);
            float basis=fmaxf(0,fminf(u,t));
            num+=basis*res[k];den+=basis;
        }
        fitted[j]=knots[j]+prior[index[j]]+num/fmaxf(1,den);
    }
    orderedFive(fitted);
    for(int j=0;j<5;j++)p[index[j]]=fitted[j]-knots[j];
    p[12]+=100*(g[7]-v[8])/(g[7]+v[8]+1.e-5f);
    // Light colour varies with the shadow/highlight relationship. No skin
    // detection or neutral restoration. Neutral film remains a mono option.
    if(c[31]==0)return;
    float illum=hypotf(v[13]-v[15],v[14]-v[16]);
    float conflict=(illum-g[11])/(1+illum+g[11]);
    // Opponent channel crossover in the middle range for mixed lighting.
    p[24]+=conflict*(v[15]-v[13])/100;
    p[25]+=conflict*(v[13]-v[15])/100;
    p[26]+=conflict*(v[14]-v[16])/100;
    p[5]-=conflict*v[13];p[6]-=conflict*v[14];
    p[22]-=conflict*(v[15]-v[13]);p[23]-=conflict*(v[16]-v[14]);
    p[4]+=100*(g[6]-v[7])/(g[6]+v[7]+1);
    for(int i=0;i<8;i++){
        int j=32+8*i,idx=28+3*i;
        if(v[j]<=0)continue;
        // Circular neighbours compete according to measured occupancy and
        // attention. Hue, density and light have independent residuals.
        int l=32+(i+7)%8*8,r=32+(i+1)%8*8;
        float rivalry=(v[r]-v[l])/(v[l]+v[r]+v[j]);
        float prominence=v[j+5]-v[28];
        float stress=v[j+4]*v[j+2];
        float spread=v[j+6];
        float split=v[j+1]-c[j+1];
        p[idx]+=rivalry*spread*(centers[i+1]-centers[i])-v[j+1]*stress-split;
        p[idx+1]+=100*(prominence*spread-stress)/(1+v[j+2]);
        p[idx+2]+=prominence*(g[5]-(v[9]-v[10]))-stress*(v[j+3]-v[2]);
    }
}
// PT022-INK. Both proposals start from C, then E starts from the measured
// response of one of them. All numbers in p are cumulative and the input
// to the next rasterisation is always the source. The estimated effect
// below allocates the midtone residual only once, it does not stand in for
// rendering the candidates.
static float inkLight(Stock s,const float *p,float l){
    float x=encode(iLab((l+16)/116));
    V ink={s.ink.x+p[52],s.ink.y+p[53],s.ink.z+p[54]};
    V v=blend((V){x,x,x},SOFTLIGHT,ink,s.gain+p[0]);
    return toLab(v).x;
}
static void solveInk(int regional,int style,int direction,const float *a,const float *c,
               const float *v,const float *g,const float *prior,float *next){
    if(style<0 || style>=12 || direction<0 || direction>1 || !a || !c ||
       !v || !g || !prior || !next)return;
    Stock s=stocks[style];
    float p[64],goal[12],meter[96];
    memcpy(p,prior,sizeof p);
    memcpy(goal,g,sizeof goal);
    memcpy(meter,v,sizeof meter);
    // Key-light vs material study. The axis depends on the position of
    // detail, the direction of the light and subject/background separation.
    float key=balance(a[19],a[20]),extent=a[3]-a[1];
    float focus=a[28]>0?balance(a[21],a[8]):0;
    float mass=balance(a[22],a[8]);
    float relief=(a[29]-a[2])+focus*(a[9]-a[10]);
    float space=hypotf(a[17],a[18]);
    float gap=sqrtf(extent)*(fabsf(key)+fabsf(mass))+fabsf(relief)+space*extent;
    float displacement=direction ? copysignf(gap,a[29]-a[2]+a[9]-a[10])
                                 : copysignf(gap,c[2]-a[2]);
    if(!regional && !prior[27]){
        goal[0]=limit(g[0]+displacement,0,100);
        float span=direction?balance(a[8],a[19]):balance(c[3]-c[1],extent);
        goal[1]=limit(g[1]+span*gap,0,goal[0]);
        goal[2]=limit(g[2]+(span-key)*gap,0,100-goal[0]);
        if(a[28]>0)goal[5]+=copysignf(gap,direction?g[5]:c[9]-c[10])*fabsf(focus);
        goal[6]=fmaxf(0,g[6]+(direction?g[10]:c[7]-a[7])*fabsf(mass));
    }
    float toe=goal[0]-goal[1]-v[1],mid=goal[0]-v[2],shoulder=goal[0]+goal[2]-v[3];
    float span=balance(goal[1]+goal[2],v[3]-v[1]);
    float reveal=balance(goal[7],v[8]);
    float densityError=balance(goal[6],v[7]);
    float shadow=balance(goal[8],v[20]/(v[8]+1e-5f));
    float glint=balance(goal[9],v[19]/(v[8]+1e-5f));
    float hueError=balance(goal[11],hypotf(v[13]-v[15],v[14]-v[16]));
    // Dark ink affects the toe more than the shoulder. Collect the two
    // signals with the current LUT/curve evidence, including shadow loss.
    float inkScale=hypotf(inkLight(s,p,a[2])-a[2],extent);
    p[0]-=(mid+toe* (1-shadow))/(inkScale+fabsf(mid)+fabsf(toe)+1);
    p[0]+=v[24]-v[23];
    if(!prior[27])p[58]=(direction ? key>0 : toe<shoulder);
    if(c[31]>0){
        // Opponent colour in the dark pass, anchored in the current
        // shadow/highlight lighting rather than a prescribed split.
        float ab=direction?focus:mass;
        float da=(v[15]-v[13])*hueError+ab*(a[13]-a[15]);
        float db=(v[16]-v[14])*hueError+ab*(a[14]-a[16]);
        p[52]+=(da+db*.5f)/100;
        p[53]-=da/100;
        p[54]-=db/100;
        if(s.grade)p[62]+=hueError;
        if(s.wheel)p[63]+=densityError-v[25];
    }
    for(int j=0;j<2;j++){
        float gain=0;
        switch(s.mode[j]-1){
            case MULTIPLY:case SOFTLIGHT:gain=-toe/(extent+fabsf(toe)+1)-v[23];break;
            case SCREEN:gain=shoulder/(extent+fabsf(shoulder)+1)-v[24];break;
            case OVERLAY:case HARDLIGHT:gain=span+glint-v[25];break;
            default:continue;
        }
        if((s.mode[j]==1+MULTIPLY || s.mode[j]==1+SOFTLIGHT) && v[23]>0 && v[20]==0)
            p[55+j]=-s.blend[j];
        else p[55+j]+=gain;
    }
    if(s.lut && c[31]>0)p[57]+=densityError+span-v[25];
    p[59]+=span*(direction?key:mass);
    if(s.texture)p[60]+=reveal+(direction?glint:shadow);
    if(p[10]>0 && p[11]>0)
        p[61]+=balance(goal[7]*(1+focus),v[21]);
    for(int j=0;j<5;j++)
        meter[j]+=inkLight(s,p,a[j])-inkLight(s,prior,a[j]);
    // PT022-INK: the five differential ink estimates can cross after D
    // has compressed a low-key image. Project only the predicted meter
    // onto the ordered SDR L* quantile domain before estimating log-slope.
    // Never attenuate the ink control or discard an actual pixel reading.
    orderedFive(meter);
    for(int j=0;j<5;j++)meter[j]=limit(meter[j],0,100);
    float adjusted[52];
    odd_step(a,c,meter,goal,p,adjusted);
    memcpy(p,adjusted,sizeof adjusted);
    if(!regional && c[31]>0){
        // Separate common illumination from a highlight/shadow split.
        // Estimate the illuminant only for positive cross-zone agreement.
        // The split stays free. No achromatic or skin colour reference.
        float dot=v[13]*v[15]+v[14]*v[16];
        float common=fmaxf(0,dot)/(sq(v[7])+fabsf(dot)+1);
        p[5]-=common*(v[13]+v[15])*.5f;
        p[6]-=common*(v[14]+v[16])*.5f;
    }
    memcpy(next,p,sizeof p);
}

// PT022-REVIEW. Independent terms exposed to both hosts. Compare target
// shape, subject separation, material evidence and colour collisions.
void odd_assess(const float *a,const float *v,const float *g,float *loss){
    float w=g[1]+g[2]+1;
    loss[0]=(fabsf(v[2]-g[0])+fabsf(v[1]-g[0]+g[1])+fabsf(v[3]-g[0]-g[2]))/(3*w);
    loss[1]=fabsf(v[9]-v[10]-g[5])/w;
    loss[2]=fabsf(v[8]-g[7])/(v[8]+g[7]+1.e-5f);
    loss[3]=v[23]+v[24]+v[25];
    loss[4]=0;
    for(int j=32;j<96;j+=8)loss[4]+=v[j]*v[j+4]*v[j+2]/(v[31]+1.e-6f);
    loss[5]=(fabsf(v[0]-g[3])+fabsf(v[4]-g[4]))/w;
    loss[6]=fabsf(v[11]-v[12]-g[10])/(1+v[7]+fabsf(g[10]));
    // Resolve tonal ambiguity with localisation of colour and highlight
    // detail. A single cast is not useful separation.
    float isolation=0;
    for(int j=32;j<96;j+=8)
        isolation+=v[j]*fabsf(v[j+5]-v[28])*v[j+6]/(v[31]+1.e-6f);
    loss[6]-=isolation;
    float dark=v[20]/(v[8]+1.e-5f), light=v[19]/(v[8]+1.e-5f);
    loss[2]+=fabsf(log1pf(dark)-log1pf(g[8]))+fabsf(log1pf(light)-log1pf(g[9]));
    loss[7]=0;
    if(v[8]<=0 || v[27]<=0)loss[7]=1;
    // Reject destruction of the majority of *resolved edge energy* into
    // contiguous endpoint plateaux, never the fraction of dark pixels.
    if(v[23]+v[24]>.5f)loss[7]+=2;
    if(v[25]>.5f && loss[4]>.5f)loss[7]+=4;
    if(!isfinite(v[5])||!isfinite(a[5]))loss[7]+=8;
    if(v[26]>.5f)loss[7]+=16;
    // loss[3..4] and the bitmask report digital faults. Do not equate
    // their absence with a good photograph. For direction and depth,
    // compare the visible lighting field to the source light direction.
    float field=hypotf(v[17],v[18]),scene=hypotf(a[17],a[18]);
    float projection=(v[17]*a[17]+v[18]*a[18])/(scene+1.e-6f);
    loss[1]+=field-projection;
    loss[6]+=fabsf(hypotf(v[13]-v[15],v[14]-v[16])-g[11])/(1+g[11]+v[7]);
    loss[6]+=fabsf(balance(v[7],g[6]));
    if(a[28]>0)loss[2]+=fabsf(balance(v[21],g[7]*(1+balance(a[21],a[8]))));
    loss[8]=loss[0]+loss[1]+loss[2]+loss[5]+loss[6];
}

void odd_adapt(int style,int direction,const float *a,const float *c,
               const float *v,const float *g,const float *prior,float *next){
    solveInk(0,style,direction,a,c,v,g,prior,next);
}
