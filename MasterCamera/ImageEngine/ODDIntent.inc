// PT023-ZONES. All measurements use the same source-derived memberships.
// An adjustment cannot improve apparent separation by moving the masks.
int odd_zones(const float *src,const uint8_t *out,int w,int h,const float *map,float *out40){
    if(!src||!map||!out40||w<1||h<1||(int64_t)w*h>4194304)return 0;
    double sum[40]={0};
    for(int i=0;i<w*h;i++){
        V x=getPixel(src,out,i),l=toLab(x);
        float edge=0,m[5];
        if(i%w)edge+=span(x,getPixel(src,out,i-1))*.5f;
        if(i>=w)edge+=span(x,getPixel(src,out,i-w))*.5f;
        weights23(map,(i%w+.5f)/w,(i/w+.5f)/h,out?toLab(readCube(src+i*4)).x:l.x,m);
        float chroma=hypotf(l.y,l.z);
        for(int j=0;j<5;j++){
            double *s=sum+j*8,k=m[j];
            s[0]+=k;s[1]+=k*l.x;s[2]+=k*l.y;s[3]+=k*l.z;
            s[4]+=k*chroma;s[5]+=k*l.x*l.x;s[6]+=k*edge;
            s[7]+=k*(max3(x)<=1.f/255 || min3(x)>=254.f/255);
        }
    }
    for(int j=0;j<40;j+=8){
        double z=sum[j];
        out40[j]=(float)(z/(w*h));
        for(int k=1;k<8;k++)out40[j+k]=(float)(sum[j+k]/fmax(1.e-12,z));
        out40[j+5]=sqrtf(fmaxf(0,out40[j+5]-sq(out40[j+1])));
    }
    return finiteVector(out40,40);
}
static float colorSpan(const float *x,const float *y){return hypotf(x[2]-y[2],x[3]-y[3]);}
static float areaReliability(const float *x){return sqrtf(x[0]);}
// PT023-INTENT. Work only from A. Solve the key, the headroom on either
// side, colour vectors and the separation of five simultaneous light fields.
// No LUT or provisional print has been seen yet.
int odd_intent(const float *a,const float *z,float *g,float *d){
    if(!a||!z||!g||!d||!finiteVector(z,40)||!finiteVector(a,96))return 0;
    const float *s=z,*k=z+8,*lamp=z+16,*r=z+24,*b=z+32;
    float span=a[4]-a[0],gap=a[3]-a[1],ladder=sqrtf(fmaxf(0,gap*span));
    float grain=balance(a[20],a[19]),texture=balance(r[6],a[8]);
    float beam=colorSpan(k,b)/(k[4]+b[4]+1);
    float glint=balance(lamp[1],a[2])*areaReliability(lamp);
    float articulate=balance(s[6],r[6]);
    float relief=areaReliability(s)*(s[1]-b[1]);
    float light=balance(a[29],a[2]);
    float key=a[2]+(a[29]-a[2])*texture+relief*articulate
            +ladder*(light*(1-grain)-glint*beam);
    // Long tails need room; a compressed midscale borrows from unoccupied
    // toe/shoulder space. Keep the range ordered even for extended colours.
    // Estimate a diffuse veil from the ambient plane, not the level
    // of a lit backdrop. Colour and shadow texture can be real reflectance.
    float haze=a[0]*areaReliability(b)/(1+b[4]+b[5]+a[0]);
    // Treat ambient blockage as a spatial fill problem when bright
    // competing light occupies a separate part of the frame.
    float diffuse=areaReliability(b)*(b[1]-a[2])/(1+span);
    float brightField=areaReliability(lamp)*balance(lamp[1],a[29]);
    float luminousContrast=balance(lamp[1]-r[1],r[5]);
    float placement=balance(a[29],a[5]);
    // Diffuse veiling light calls for a denser key. Low-key scenes
    // with an isolated bright source instead need diffuse fill.
    key-=ladder*(haze*(1+texture)+diffuse+brightField*texture+beam*placement);
    g[0]=limit(key,0,100);
    float tail=a[1]-a[0],head=a[4]-a[3];
    float breadth=balance(ladder,gap)+beam*texture-glint-grain*balance(a[20],a[8]);
    float left=(a[2]-a[1])*(1+breadth)+tail*balance(a[8],a[20]);
    // Compensate for a raised key in the shadow toe. Do not lift a
    // black floor simply because the illuminated midrange needs fill.
    float occlusion=(a[2]-a[1])/(1+a[2]-a[0]);
    // A falling key is not a fill. Fit its toe from the measured
    // deep range instead of subtracting the key change a second time.
    if (g[0]>a[2]) left+=occlusion*(g[0]-a[2]);
    float right=(a[3]-a[2])*(1+breadth)+head*balance(a[8],a[19]);
    right-=luminousContrast*brightField*gap;

    // Separate dark/material fill from the unstructured black floor.
    left-=balance(r[6],b[6])*brightField*tail;
    g[1]=limit(left,0,g[0]);g[2]=limit(right,0,100-g[0]);
    g[3]=limit(g[0]-g[1]-tail*(1+texture),0,g[0]-g[1]);
    g[4]=limit(g[0]+g[2]+head*(1+grain),g[0]+g[2],100);
    float warm=balance(k[4],b[4]),weight=balance(k[6],b[6]);
    float conflict=colorSpan(s,lamp)/(1+s[4]+lamp[4]);
    float colourDemand=balance(k[4]+s[4],lamp[4]+b[4])+beam*weight-a[30]*glint;
    g[5]=(a[9]-a[10])+relief*texture;
    g[6]=fmaxf(0,a[7]*(1+colourDemand*areaReliability(k)));
    g[7]=a[8]*expf((texture*balance(ladder,gap)-grain*grain+weight*glint));
    g[8]=a[20]/(a[8]+1.e-6f);g[9]=a[19]/(a[8]+1.e-6f);
    g[10]=a[11]-a[12]+(s[4]-b[4])*areaReliability(s)*warm;
    g[11]=hypotf(a[13]-a[15],a[14]-a[16])*(1+beam*warm);
    memcpy(d,z,40*sizeof(float));
    float exposure=g[0]-a[2], spread=k[1]-b[1];
    float scatter=lamp[1]-r[1];
    float distraction=areaReliability(lamp)*(1+conflict)*balance(lamp[1],r[1]);
    float emphasis=beam*areaReliability(k)+warm*texture;
    float shafts=balance(k[4],b[4])*areaReliability(k);
    float wash=brightField*balance(lamp[5],b[5]);
    float bounce=balance(r[5],b[5])+balance(r[6],b[6]);
    float veil=areaReliability(lamp)*balance(lamp[1]-a[2],tail);
    float lightScale=balance(s[5],r[5]);
    float edgeRatio=balance(b[5],r[5]);
    // Separate subject modelling, diffuse coloured light, self-luminous
    // competition, structured surfaces and the environmental wash.
    float lightL[5]={
        (s[1]-b[1])*articulate+ladder*(distraction+texture*balance(r[1],s[1]))*areaReliability(s),
        spread*(emphasis+shafts)-wash*ladder*lightScale,
        -scatter*(veil+distraction)*areaReliability(lamp),
        (a[2]-r[1])*texture+ladder*(edgeRatio+bounce*distraction)*areaReliability(r),
        -(beam*spread+tail*areaReliability(k))*areaReliability(b)*balance(b[1],tail)+tail*balance(a[20],a[8])
    };
    float saturation[5]={warm*articulate,emphasis+warm, -distraction,
                         balance(r[4],b[4])*texture, -colourDemand*areaReliability(s)};
    float cast[5]={areaReliability(s)*balance(k[4],s[4]),emphasis,-distraction,weight*beam,-emphasis*areaReliability(k)};
    for(int j=0;j<5;j++){
        const float *x=z+8*j;float *p=d+8*j;
        if(x[0]<=0)continue;
        p[1]=limit(x[1]+exposure+lightL[j],0,100);
        for(int i=2;i<=3;i++)p[i]=x[i]+cast[j]*(k[i]-(j==0?s[i]:b[i]));
        p[4]=fmaxf(0,x[4]*(1+saturation[j]));
        // Redistribute texture away from the flat light source and
        // toward the structured plane when a source competes for attention.
        float detailNeed=balance(lamp[1],r[1])*areaReliability(lamp);
        float form=balance(x[6],a[8])*balance(ladder,gap)+texture*balance(x[5],a[6]);
        if(j==3)form+=detailNeed;
        if(j==2)form-=detailNeed;
        p[5]=x[5]*expf(form);p[6]=x[6]*expf(form+balance(g[7],a[8]));
    }
    return finiteVector(g,12)&&finiteVector(d,40);
}


// PT023-SOLVE. Distribute a single correction between the global response
// and the layer residuals. Re-evaluate the *same* brief after printing D.
int odd_develop(int style,int dir,const float *a,const float *c,const float *v,const float *g,
                const float *prior,const float *z,const float *d,const float *current,float *p){
    if(style<0||style>=12||dir<0||dir>1||!a||!c||!v||!g||!prior||!z||!d||!current||!p)return 0;
    float goal[12];memcpy(goal,g,sizeof goal);
    const float *s=z,*k=z+8,*lamp=z+16,*r=z+24,*b=z+32;
    float area=areaReliability(s),key=areaReliability(k),spill=areaReliability(lamp);
    float light=(d[9]-d[33])-(k[1]-b[1]);
    float surface=(d[25]-d[17])-(r[1]-lamp[1]);
    float mood=dir ? surface*spill*balance(r[5],lamp[5]) : -light*key;
    float pivot=limit(g[0]+mood,0,100);
    goal[0]=pivot;
    goal[1]=limit(g[1]+mood*balance(b[5],k[5]),0,pivot);
    goal[2]=limit(g[2]+mood*balance(lamp[5],r[5]),0,100-pivot);
    goal[6]=fmaxf(0,g[6]+(dir?(d[28]-r[4]):(d[12]-k[4]))*key);
    memcpy(p,prior,96*sizeof(float));
    solveInk(1,style,dir,a,c,v,goal,prior,p);
    // PT023-RESPONSE. Model the authored curve and the global log slope
    // as two contributors to the SAME exposure range. An ink print with a
    // steep S bend and a negative requested slope must not steepen that
    // same S bend because the brightest part of the scene is featureless.
    float leverage=balance(c[3]-c[1],a[3]-a[1]);
    float change=p[14]-prior[14];
    float bending=balance(c[2]-c[1],c[3]-c[2]);
    float bendDemand=balance(goal[1],goal[2])-balance(v[2]-v[1],v[3]-v[2]);
    float scale=change*leverage+bendDemand*bending;
    p[59]=prior[59]+scale;
    p[14]-=scale*leverage;
    // A real mask replaces the old Gaussian spot; do not pay for the
    // same correction twice. Its coordinates remain in the evidence.
    p[7]=p[18]=p[19]=p[20]=p[21]=p[61]=0;
    if(!prior[27])p[95]=dir!=0;
    // Fit a common light colour separately from selective layer colour.
    float delta[4]={0},total=0;
    for(int j=0;j<5;j++){
        int t=j*8;
        float mass=z[t];total+=mass;
        for(int i=0;i<4;i++)delta[i]+=mass*(d[t+1+i]-current[t+1+i]);
    }
    for(int i=0;i<4;i++)delta[i]/=fmaxf(1e-6f,total);
    if(c[31]>0){
        p[5]=prior[5]+delta[1];p[6]=prior[6]+delta[2];
        // Use the hue of the directional light rather than creating a
        // complementary hue on the shadow side.
        for(int j=0;j<2;j++)if(stocks[style].mode[j]){
            int t=j?32:8;
            float da=(d[t+2]-current[t+2]-delta[1])*.01f;
            float db=(d[t+3]-current[t+3]-delta[2])*.01f;
            p[89+j*3]+=da+db*.5f;p[90+j*3]-=da;p[91+j*3]-=db;
        }
    }
    for(int j=0;j<5;j++){
        int t=j*8;
        const float *x=current+t,*y=d+t;
        if(z[t]<=0)continue;
        float *q=p+64+j*5;
        float ctl=dir ? balance(x[6],v[8]) : balance(x[4],v[7]);
        float separation=(y[1]-x[1])-delta[0];
        // Separate residual shift from local contrast. Offset layers are
        // fitted to relative illumination, not to a second exposure error.
        float support=(x[1]-pivot)/(1+v[3]-v[1]);
        // The estimated common curve acts at the *current* zone location.
        // Subtract its differential shift, including the pivot.
        separation-=support*((goal[1]+goal[2])-(v[3]-v[1]));
        // Model the common contrast change before assigning any local slope.
        float slope=balance(y[5],x[5]*expf(p[14]-prior[14]))*balance(x[6],v[8])
                   +balance(y[6],x[6])*ctl;
        q[4]+=slope;
        q[0]+=separation-slope*(x[1]-pivot);
        if(c[31]>0){
            float density=balance(y[4],x[4])-balance(goal[6],v[7]);
            q[3]+=100*density;
            q[1]+=y[2]-x[2]-delta[1]-density*x[2];
            q[2]+=y[3]-x[3]-delta[2]-density*x[3];
        }
    }
    // The angular displacement responds to the actual opposing colours.
    // Coverage never selects a scene preset.
    for(int h=0;h<8;h++){
        int j=32+8*h,idx=28+3*h;
        if(c[31]<=0 || v[j]<=0)continue;
        float focus=v[j+5]-v[28];
        float bandWidth=centers[h+1]-centers[h];
        float chromaticShare=v[j]/(1.e-6f+v[31]);
        float angle=balance(k[3],b[3])*balance(k[4],b[4]);
        // Shift overlapping hue populations apart along the measured
        // colour axis. No named colour or scene selects a fixed angle.
        float offset=balance(k[4],lamp[4])*balance(k[1],b[1]);
        float neighbour=balance(a[32+(h+1)%8*8],a[32+(h+7)%8*8]);
        // Compare colours at their actual measured support. An empty or
        // clipped band is not evidence for rotating towards its centre.
        float drift=prior[27] ? v[j+1]-c[j+1] : 0;
        p[idx]=prior[idx]+chromaticShare*(bandWidth*(angle*balance(v[j+3],v[2])-neighbour*offset)
                                           -drift);
        float density=balance(goal[6],v[7]);
        float lightRole=balance(v[j+3],v[2]);
        // Resolve density against the field that actually contains the band.
        // A channel on a rail is not proof of texture loss (sun, neon).
        float body=(v[j+3]-v[2])/(1+v[4]-v[0]);
        float high=balance(d[20],lamp[4]),low=balance(d[36],b[4]);
        float relation=balance(v[j+7],v[8])*balance(d[28],r[4]);
        p[idx+1]=prior[idx+1]+100*(focus*area*balance(d[4],s[4])
            +density*balance(v[j+2],v[31])+body*(high-low)+relation);
        // Keep rail occupancy in the fault audit, not as a sign for L.
        // A clipped sun and a dark coloured surface can both hit a rail.
        float prevRole=(c[j+3]-c[2])-(v[j+3]-v[2]);
        p[idx+2]=prior[idx+2]+focus*surface*area+lightRole*light*key+
                 chromaticShare*prevRole;
    }
    return finiteVector(p,96);
}

// PT023-REVIEW. Compare lighting hierarchy, colour vectors, texture,
// spatial separation and tonal readability. No access to template index,
// solver direction, iteration count or distance between output RGB and A.
int odd_review(const float *a,const float *v,const float *g,const float *z,const float *d,
               const float *x,float *loss){
    if(!a||!v||!g||!z||!d||!x||!loss||!finiteVector(x,40))return 0;
    odd_assess(a,v,g,loss);
    float range=1+g[1]+g[2],form=0,material=0,hueCost=0,weights=0;
    float hierarchy=0,space=0;
    for(int j=0;j<5;j++){
        const float *i=z+8*j,*u=x+8*j,*q=d+8*j;
        if(i[0]<=0)continue;
        float m=areaReliability(i);
        weights+=m;
        float turn=hypotf(u[2]-q[2],u[3]-q[3])/(1+q[4]+u[4]);
        hueCost+=m*(turn+fabsf(balance(q[4],u[4])));
        material+=m*(fabsf(balance(q[5],u[5]))+fabsf(balance(q[6],u[6])));
        form+=m*fabsf(q[1]-u[1])/range;
        if(i[6]>2.f/255 && u[7]>.5f && u[6]<1.f/255 && i[7]<.5f)loss[7]=(float)((int)loss[7]|32);
    }
    // A self-luminous competitor and texture on a subject do not carry
    // the same visual weight. Compare hierarchy and retained texture,
    // not just a single measured brightness gap.
    const int pairs[][2]={{0,4},{1,4},{3,2},{3,4},{0,2}};
    float total=0;
    for(int j=0;j<5;j++){
        int p=pairs[j][0]*8,q=pairs[j][1]*8;
        float weight=sqrtf(z[p]*z[q]);
        if(!weight)continue;
        total+=weight;
        float relation=x[p+1]-x[q+1],desired=d[p+1]-d[q+1];
        float modelling=balance(x[p+6],x[q+6]);
        float sal=relation/range+modelling+balance(x[p+4],x[q+4]);
        float want=desired/range+balance(d[p+6],d[q+6])+balance(d[p+4],d[q+4]);
        hierarchy+=weight*fabsf(sal-want);
        // Space measures the light-colour vector and the gradient of
        // surface modelling. It casts no second vote for brightness.
        float da=(x[p+2]-x[q+2])-(d[p+2]-d[q+2]);
        float db=(x[p+3]-x[q+3])-(d[p+3]-d[q+3]);
        space+=weight*(hypotf(da,db)/(1+d[p+4]+d[q+4])+
            fabsf(balance(x[p+5],x[q+5])-balance(d[p+5],d[q+5])));
    }
    float w=fmaxf(1.e-6f,weights);
    loss[0]=form/w+fabsf(balance(v[3]-v[1],g[1]+g[2]));
    loss[1]=hierarchy/fmaxf(1.e-6f,total);
    loss[2]=material/w;
    loss[5]=space/fmaxf(1.e-6f,total);
    loss[6]=hueCost/w;
    loss[8]=loss[0]+loss[1]+loss[2]+loss[5]+loss[6];
    return finiteVector(loss,9);
}
