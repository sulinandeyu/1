// PT024-BLIND. No access to masks, source objective, recipe, iteration,
// filenames or a solver's residual. All observations recomputed from RGB.
// Aesthetic proxies for blind comparison only, not labels from a photographer.
static float pair24(V p,V q){
    return hypotf(p.y-q.y,p.z-q.z);
}
static float contrast24(float a,float b){
    return sqrtf(fabsf(a-b)/(100+fabsf(a-b)));
}
int odd_blind(const float *src,const uint8_t *out,int w,int h,float *v){
    if(!src||!v||w<1||h<1||(int64_t)w*h>4194304)return 0;
    int n=w*h;
    V *pairs=malloc(2*n*sizeof(V));
    if(!pairs)return 0;
    V *after=pairs+n;
    float info[96]={0},empty[4]={0};
    // The reference gets the same 8-bit display precision as every
    // other print. Preserve the floating A for independent attention only.
    uint8_t *quantized=NULL;
    if(!out){
        quantized=malloc(4*n);
        if(!quantized){free(pairs);return 0;}
        for(int i=0;i<4*n;i++)quantized[i]=byte(src[i]);
        out=quantized;
    }
    if(!odd_measure(src,out,w,h,empty,info)){
        free(quantized);free(pairs);return 0;
    }
    double avg=0,colour=0;
    for(int i=0;i<n;i++){
        pairs[i]=toLab(readCube(src+4*i));
        after[i]=toLab(getPixel(src,out,i));
        avg+=pairs[i].x;colour+=hypotf(pairs[i].y,pairs[i].z);
    }
    free(quantized);avg/=n;colour/=n;
    // Centre-surround responses at separate detail and compositional scales.
    // A defines the evidence for an edge or an attention peak; the print
    // defines its visibility, palette and modelling.
    double balanceLight=0,excess=0,shadow=0,glow=0,chromaEdge=0,edge=0;
    double gradPower=0, edgeMass=0;
    double anchor=0,falloff=0,attention=0,structure=0,surface=0;
    double textureZone=0,plainZone=0,textureEnergy=0,plainEnergy=0,modelling=0,spread=0;
    double warm=0,depth=0,hueScatter=0,mass=0,halo=0,band=0;
    int far=(w<h?w:h)/8+1;
    for(int i=0;i<n;i++){
        V p=pairs[i],q=after[i];int x=i%w,y=i/w;
        int r=y*w+reflect(x+far,w),s=reflect(y+far,h)*w+x;
        int dx=y*w+reflect(x+1,w),dy=reflect(y+1,h)*w+x;
        float weight=0,wide=0,near=0,tint=0,sourceWide=0;
        for(int j=0;j<2;j++){
            int l=j?r:s,k=j?dx:dy;
            V f=after[l],b=after[k];
            float e=p.x-pairs[k].x,t=q.x-b.x;
            float ad=fabsf(e),bd=fabsf(t);

            float evidence=ad/(1+ad);
            weight+=evidence;
            float continuity=log1pf(bd)/(1+log1pf(bd));
            structure+=evidence;
            // Effective number of resolved transitions, independent of
            // multiplying the contrast of the entire scene.
            // A change in gradient sign versus A does not decide material.
            // Does the print describe a surface across scales, or isolated
            // spikes? Compare with its own gradient over a wider span.
            int farEdge=j?reflect(y+3,h)*w+x:y*w+reflect(x+3,w);
            float interval=fabsf(q.x-after[farEdge].x);
            double resolved=log1pf(bd)*sqrtf(interval/(1+interval));
            gradPower+=resolved*resolved;edgeMass+=resolved;
            surface+=sqrtf(continuity*interval/(1+interval));
            // A large *change* of contrast is not a halo. Look for an
            // isolated extremum or an inversion in the candidate itself.
            int other=j?y*w+reflect(x-1,w):reflect(y-1,h)*w+x;
            float reverse=q.x-after[other].x;
            if(t*reverse>0)halo+=fminf(bd,fabsf(reverse))/(1+bd+fabsf(reverse))*(1-evidence);
            edge+=bd;
            chromaEdge+=pair24(q,b);
            shadow+=continuity*(100-q.x)/100;
            glow+=continuity*q.x/100;
            band+=pair24(q,b)/((1+bd)*(1+pair24(q,b)));
            float space=contrast24(q.x,f.x);
            float dc=pair24(q,f);
            float hue=dc/(1+hypotf(q.y,q.z)+hypotf(f.y,f.z));
            wide+=space;near+=continuity;tint+=hue;
            sourceWide+=contrast24(p.x,pairs[l].x)+pair24(p,pairs[l])/(1+colour+pair24(p,pairs[l]));
            warm+=fabsf(q.z-f.z)/(1+dc)*space;
        }
        // Prefer coherent foreground structure over a bright smooth field
        // with a large surround difference, even when that field is colourful.
        float m=sourceWide*weight*weight/(1+contrast24(p.x,(float)avg));
        float prominence=(wide+tint)*near;
        attention+=m*prominence;anchor+=m;falloff+=prominence;
        // Measure shadows around visible edges independently of the solver.
        // A flat luminous endpoint is counted only where structure disappears.

        balanceLight+=weight*sqrtf(fmaxf(0,q.x*(100-q.x)))/100;
        excess+=weight*(q.x<=1||q.x>=99)*(near==0);
        // Compare light modelling across rather than inside surface classes.
        // A single contrast boost must not earn simultaneous depth,
        // prominence and material votes merely by increasing every gradient.
        float textured=weight*.5f;
        textureZone+=textured;plainZone+=1-textured;
        float energy=(q.x/100)*(1+near);
        textureEnergy+=textured*energy;
        plainEnergy+=(1-textured)*energy;
        depth+=wide*near/(1+wide+near);
        // Relative modulation of structured planes against the wash of
        // a broad source. Separate pin lights from featureless highlights.
        float lit=powf((q.x+16)/116,3);
        spread+=lit;
        modelling+=lit*near;
        double c=hypot(q.y,q.z);
        // Concentrated hue families and cross-field differences, penalise
        // colour jumps across smooth surfaces rather than any hue choice.
        mass+=c;
        hueScatter+=c*tint;
    }
    free(pairs);
    double density=0,entropy=0;
    for(int j=32;j<96;j+=8){
        float t=info[j]/(info[31]+1.e-6f);
        if(t>0)entropy-=t*log(t);
        density+=t*info[j+4]*info[j+2];
    }
    double failure=info[23]+info[24]+info[25]+info[26];
    int flags=0;
    if(info[8]<=0||info[27]<=0)flags|=1;
    if(info[23]+info[24]>.5)flags|=2;
    if(info[25]>.5&&density>.5)flags|=4;
    if(info[26]>.5)flags|=16;
    // Loss axes. Each vote is ordinal; the last cell is diagnostic only.
    // Lighting is read from the two flanks of the distribution.
    // Colour and texture can contribute to attention independently.
    v[0]=(float)((excess-balanceLight)/(structure+1.e-8)-sqrt(shadow*glow)/n-info[27]/log2(401));
    v[1]=(float)(-attention*n/((anchor+1.e-8)*(falloff+1.e-8)));
    v[2]=(float)(halo/n-surface/(2*n)+info[26]-edgeMass*edgeMass/(2*n*gradPower+1.e-8));
    v[3]=(float)failure;
    v[4]=(float)density;
    double ratio=(textureEnergy/(textureZone+1.e-8))/(plainEnergy/(plainZone+1.e-8)+1.e-8);
    v[5]=(float)((halo-warm)/n-log1p(ratio)-modelling/(1.e-8+spread)-depth/(1.e-8+falloff));
    v[6]=(float)(band/n+density-hueScatter/(mass+1.e-8)/(1+entropy)-log1p(chromaEdge/n)/log1p(1+edge/n));
    v[7]=(float)flags;
    v[8]=v[0]+v[1]+v[2]+v[5]+v[6];
    return finiteVector(v,9);
}
