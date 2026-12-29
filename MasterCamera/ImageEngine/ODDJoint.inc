// PT024-BRIEF. Per-image light and colour relationships, before seeing a stock.
// z: five source memberships x {mass, L*, a*, b*, C*, sigma, gradient, rail}.
// The diffuse plane and the bright tail answer different questions.
int odd_brief(const float *a,const float *z,const float *scene,float *g,float *d){
    if(!a||!z||!scene||!g||!d||!finiteVector(a,96)||!finiteVector(z,40)||!finiteVector(scene,32))return 0;
    const float *s=z,*k=z+8,*l=z+16,*r=z+24,*b=z+32;
    float range=a[4]-a[0],width=a[3]-a[1],bottom=a[1]-a[0],top=a[4]-a[3];
    float back=balance(l[1],s[1])*sqrtf(l[0]);
    float lightDir=hypotf(scene[0]-scene[11],scene[1]-scene[12]);
    float dim=balance(scene[16],scene[15]),relief=balance(r[6],b[6]);
    float reflections=balance(scene[15],scene[20]);
    // A raised, low-colour diffuse floor consumes separation. Subtract
    // the estimated veil only once, progressively leaving point lights out.
    float veil=a[0]*(1-balance(b[4],b[5]))*balance(range,width);
    float pedestal=a[0]*(1-balance(b[4],b[5]))*(1-balance(b[6],r[6]));
    float spec=sqrtf(l[0])*balance(l[1],r[1]);
    float diffuse=balance(r[1],b[1]);
    float fog=balance(b[5],b[4])*balance(a[8],b[6]);
    float lift=bottom*balance(r[6],s[6])*balance(100-a[4],a[0]);
    float center=a[2]+lift-veil-width*(spec*balance(b[1],s[1])+diffuse*fog)
                          +(a[29]-a[5])*balance(r[6],k[6]);
    // Recover the readable flank of a backlit surface and expose a
    // competing diffuse highlight separately. Avoid lifting its black floor.
    float surround=balance(l[1],r[1])*balance(scene[20],scene[15]);
    float fill=(l[1]-b[1])*surround;
    float toe=fill+bottom*balance(r[6],a[8])+(a[2]-a[1])*balance(a[20],a[19])*sqrtf(r[0]);
    float black=a[0]-veil+bottom*dim*spec;
    float white=a[4]+(100-a[4])*balance(scene[15],scene[16])-top*spec*back;
    float anchors[]={black,a[1]+toe-veil,center,
        a[3]+top*reflections*lightDir-(a[3]-a[2])*spec*lightDir,white};
    orderedFive(anchors);
    for(int j=0;j<5;j++)anchors[j]=limit(anchors[j],0,100);
    g[0]=anchors[2];g[1]=anchors[2]-anchors[1];g[2]=anchors[3]-anchors[2];
    g[3]=anchors[0];g[4]=anchors[4];
    float beam=hypotf(scene[7]-scene[9],scene[8]-scene[10]);
    float cold=balance(scene[30],scene[31]),crowd=0;
    for(int j=32;j<96;j+=8)crowd+=sq(a[j]/(1.e-6f+a[31]));
    float chroma=balance(r[4],l[4])*relief+balance(s[4],b[4])*beam
                 -balance(a[7],a[6])*crowd-scene[19];
    g[5]=s[1]-b[1]+width*(back+relief*lightDir);
    g[6]=a[7]*expf(chroma);
    g[7]=a[8]*expf(balance(range,width)*relief-fog*dim);
    g[8]=dim;g[9]=reflections;
    g[10]=s[4]-b[4]+a[7]*(1-crowd)*relief;
    g[11]=colorSpan(k,b)*(1+beam);
    memcpy(d,z,40*sizeof(float));
    // Local demands are offsets from the warped tonal scale, never a second EV.
    float focus=balance(s[6],b[6]),main=balance(k[4],b[4]);
    float exposure[]={fill+width*(back*lightDir+focus*balance(r[1],s[1])),
        (k[1]-b[1])*main*balance(k[6],l[6]),-top*spec*(1-reflections)-width*surround,
        fill+width*balance(b[1],r[1])*relief,-width*(spec*lightDir+fog*relief)};
    float emphasis[]={balance(r[4],s[4])+focus*beam,main*(1-crowd),-spec,
                      balance(r[6],s[6])*beam,-main*beam-crowd*fog};
    for(int j=0;j<5;j++){
        int t=j*8;
        if(!z[t])continue;
        float tint=(emphasis[j]+cold*dim)*lightDir;
        float scattered=pedestal*(1-ramp(z[t+1],a[2],a[4]+1))*z[t+1]/(a[2]+z[t+4]+1);
        d[t+1]=limit(z[t+1]+exposure[j]-scattered,0,100);
        d[t+2]=z[t+2]+tint*(k[2]-b[2]);
        d[t+3]=z[t+3]+tint*(k[3]-b[3]);
        d[t+4]=z[t+4]*expf(emphasis[j]);
        float structure=balance(z[t+6],a[8])*balance(width,z[t+5])
                 +balance(z[t+5],a[6])*balance(range,width);
        d[t+5]=z[t+5]*expf(structure);
        d[t+6]=z[t+6]*expf(structure+balance(g[7],a[8]));
    }
    return finiteVector(g,12)&&finiteVector(d,40);
}

// PT024-JOINT. Overdetermined Gauss-Newton system in display-referred Lab.
// Every column is a real finite perturbation through the *complete* stock,
// transfer function, colour wheels, local masks and display projection.
// A 20x20 stratified probe estimates derivatives only. Residuals are read
// from the actual full decision raster, including the selected D for E.
enum { SIDE24=20, SAMPLES24=SIDE24*SIDE24, K24=96 };
static float scale24(int j){
    // Differential probes in native units. These are not parameter limits.
    if(j==13)return .125f;
    if(j==14||j==61||(j>=64&&j<89&&j%5==3))return .06f;
    if(j==0||(j>=52&&j<=57)||(j>=89&&j<=94)||j==59||j==60||j==62||j==63)return .16f;
    if(j>=24&&j<=26)return .08f;
    if(j>=28&&j<52)return (j-28)%3==1?12:6;
    if(j==12)return 40;
    if(j==4||(j>=64&&j<89&&j%5==2))return 10;
    return 3;
}
static float map24(float l,const float *a,const float *g){
    const float y[]={g[3],g[0]-g[1],g[0],g[0]+g[2],g[4]};
    float x=0,v=0;
    for(int j=0;j<=5;j++){
        float end=j==5?100:a[j],to=j==5?100:y[j];
        if(l<=end&&end>x)return v+(to-v)*(l-x)/(end-x);
        if(end>x){x=end;v=to;}
    }
    return l;
}
static V want24(V q,V direct,V raw,float neighbour,const float *m,const float *a,const float *z,
                const float *g,const float *d,int relative){
    float gain=(g[6]-a[7])/(1+a[7]);
    float norm=0,light=0,tint=0,warm=0,sat=0,texture=0;
    for(int j=0;j<5;j++){
        int t=8*j;
        float k=m[j];norm+=k;
        light+=k*(d[t+1]-z[t+1]);tint+=k*(d[t+2]-z[t+2]);
        warm+=k*(d[t+3]-z[t+3]);sat+=k*(d[t+4]-z[t+4])/(1+z[t+4]);
        texture+=k*balance(d[t+6],z[t+6]);
    }
    float weight=1/fmaxf(norm,1.e-6f);
    float tap=q.x-neighbour;
    // Separate a low-frequency light shift from the resolved surface.
    // Subtract the displacement already provided at that surface's
    // centre. Use the dye's internal modelling on the layer-first path.
    float shift=0,model=0;
    for(int j=0;j<5;j++){
        float mid=z[8*j+1];
        float position=map24(mid,a,g)-mid;
        shift+=weight*m[j]*position;
        model+=weight*m[j]*balance(z[8*j+6],a[8]);
    }
    float diffuse=balance(z[17],z[25])*balance(z[30],z[22]);
    float relief=(m[0]+m[3])*(1-m[2]);
    float track=map24(q.x,a,g)-shift;
    float beam=diffuse*(z[17]-z[25])*ramp(q.x,0,a[2]+1)*(1-m[2]);
    float lum=(relative?direct.x:track+(direct.x-q.x)*relief)
             +light*weight+tap*texture*weight+beam;
    // Make detail visible without raising the black floor of empty shadows.
    float fill=balance(z[30],z[22])*(a[2]-a[1])*ramp(q.x,0,a[1]+1);
    float competing=balance(z[17],z[1])*(1-m[2])*balance(z[30],z[38]);
    lum+=(fill*(1+model)+competing*(a[3]-a[1]))*(1-ramp(q.x,a[1],a[2]+1))*(1-m[2]);
    float rival=(m[1]+m[2])*balance(z[12],z[28]);
    gain-=rival;
    float radius=hypotf(q.y,q.z);
    int h=sector(hue(raw)),next=(h+1)%8;
    float u=ramp(hue(raw),centers[h],centers[h+1]),axis=0,chroma=0;
    for(int j=0;j<2;j++){
        int c=j?next:h,p=32+c*8;
        float k=j?u:1-u;
        float share=a[p]/(a[31]+1.e-6f);
        float sides=balance(a[32+8*((c+1)%8)],a[32+8*((c+7)%8)]);
        float active=a[p+5]-a[28]+balance(a[p+7],a[8]);
        axis+=k*sides*share*(active+balance(a[p+2],a[p+6]))*a[p+6];
        chroma+=k*(active*(1-share)-a[p+4]*a[p+2]);
    }
    // Separate a scarce accent from a competing hue. Account for dense
    // colours near the gamut boundary without making a protected class.
    float distribution=balance(radius,a[7]);
    float intensity=expf(chroma+weight*sat+gain*balance(a[6],radius)-rival*distribution);
    // Spatially separate the key dye from stray luminous washes.
    intensity*=expf(-m[2]*diffuse-(m[4]+m[2])*rival);
    // Use the authored colour separation as the basis; respond to
    // chromatic clutter rather than fitting every original RGB sample.
    float weightHue=(1+radius)/(1+radius+hypotf(direct.y-q.y,direct.z-q.z));
    V baseColour=rotate(q,atan2f(q.y*direct.z-q.z*direct.y,q.y*direct.y+q.z*direct.z)*weightHue);
    float strength=(m[2]+m[4])*balance(radius,a[7]);
    V out=rotate((V){0,baseColour.y+strength*(q.y-direct.y),baseColour.z+strength*(q.z-direct.z)},axis);
    float direction=balance(z[9],z[33])+m[0]+m[1];
    out.y+=(direct.y-q.y)*(1-distribution)*direction;
    out.z+=(direct.z-q.z)*(1-distribution)*direction;
    if(relative){
        out=rotate(direct,axis);
        intensity=expf(chroma+weight*sat-rival);
    }
    out.x=lum;out.y=out.y*intensity+tint*weight;out.z=out.z*intensity+warm*weight;
    return out;
}

static int active24(int j,int branch,Stock t,const float *a){
    if((j>=8&&j<=11)||j==15||j==27||j==58||j==95)return 0;
    if(j==57&&!t.lut)return 0;
    if(j==60&&!t.texture)return 0;
    if(j==62&&!t.grade)return 0;
    if(j==63&&!t.wheel)return 0;
    if((j==55||(j>=89&&j<92))&&!t.mode[0])return 0;
    if((j==56||(j>=92&&j<95))&&!t.mode[1])return 0;
    if(j>=28&&j<52&&!a[32+8*((j-28)/3)])return 0;
    // The second basis studies a layer-first solution with no global EV.
    // A feedback iteration reopens all interacting controls.
    if(branch==1&&(j==13||j==14||j==4||j==5||j==6))return 0;
    if(branch==0&&((j>=52&&j<=63)||j>=89))return 0;
    return 1;
}

static void fit24(double matrix[][K24+1],int n,float *dx,float *diag){
    // Solve J'J using Cholesky; regularise the unobservable subspace
    // at the measured print quantisation noise floor. No fit to A.
    double sum=0;
    for(int j=0;j<n;j++)sum+=matrix[j][j];
    double ridge=sum/(n*sqrt((double)SAMPLES24))+1.e-7;
    diag[0]=(float)ridge;
    for(int i=0;i<n;i++){
        double *row=matrix[i];
        row[i]+=ridge;
        for(int j=0;j<=i;j++){
            double x=row[j];
            for(int k=0;k<j;k++)x-=row[k]*matrix[j][k];
            row[j]=i==j?sqrt(fmax(x,1.e-12)):x/matrix[j][j];
        }
        for(int k=0;k<i;k++)row[n]-=row[k]*matrix[k][n];
        row[n]/=row[i];
    }
    for(int i=n-1;i>=0;i--){
        double b=matrix[i][n];
        for(int k=i+1;k<n;k++)b-=matrix[k][i]*dx[k];
        dx[i]=(float)(b/matrix[i][i]);
    }
}

int odd_joint(int style,const float *table,int count,int branch,const float *src,
              const uint8_t *originalPrint,const uint8_t *previous,int w,int h,const float *atlas,const float *a,const float *z,
              const float *g,const float *d,const float *prior,float *p,float *diag){
    if(!src||!originalPrint||!previous||!p||!diag||!prior||!atlas||!z||!g||!d||!a||style<0||style>=12||
       w<=0||h<=0||(int64_t)w*h>4194304||branch<0||branch>3)return 0;
    int ok=0,ids[96],n=0;
    float *u=malloc((96+FIELD_SIZE)*sizeof(float));
    V *deriv=malloc(sizeof(V)*SAMPLES24*96);
    double (*matrix)[K24+1]=calloc(K24,sizeof(*matrix));
    if(!u||!deriv||!matrix)goto release;
    memcpy(u,prior,96*sizeof(float));memcpy(u+96,atlas,FIELD_SIZE*sizeof(float));
    memset(diag,0,64*sizeof(float));
    if(!prior[27]){
        u[15]=g[0];u[27]=1;
        u[58]=branch==1;u[95]=branch==1;
    }
    float probe[4*SAMPLES24];
    V err[SAMPLES24],base[SAMPLES24];
    uint8_t screen[4*SAMPLES24];
    double total=0;
    for(int i=0;i<SAMPLES24;i++){
        float x=(i%SIDE24+.5f)/SIDE24,y=(i/SIDE24+.5f)/SIDE24;
        int ix=(int)(x*w),iy=(int)(y*h),k=iy*w+ix;
        memcpy(probe+i*4,src+4*k,4*sizeof(float));
        V rgb=readCube(src+4*k),q=toLab(rgb);
        float m[5];
        weights23(atlas,x,y,q.x,m);
        for(int j=0;j<5;j++)for(int l=0;l<5;l++)diag[4+j*5+l]+=m[j]*m[l]/SAMPLES24;
        int off=ix?k-1:k;
        float near=(toLab(readCube(src+4*off)).x+toLab(readCube(src+4*(iy?k-w:k))).x)/2;
        V aim=want24(q,toLab(getPixel(src,originalPrint,k)),rgb,near,m,a,z,g,d,u[95]!=0),at=toLab(getPixel(src,previous,k));
        err[i]=(V){aim.x-at.x,aim.y-at.y,aim.z-at.z};
        total+=sq(err[i].x)+sq(err[i].y)+sq(err[i].z);
    }
    diag[1]=(float)sqrt(total/SAMPLES24);
    for(int j=-1;j<96;j++){
        if(j>=0&&!active24(j,branch,stocks[style],a))continue;
        float old=0;
        if(j>=0){old=u[j];u[j]+=scale24(j);}
        if(!odd_print(style,table,count,u,96+FIELD_SIZE,probe,screen,SIDE24,SIDE24,0,0,SIDE24,SIDE24))goto release;
        if(j>=0)u[j]=old;
        V *v=deriv+n*SAMPLES24;
        for(int i=0;i<SAMPLES24;i++){
            V b=toLab(getPixel(probe,screen,i));
            if(j<0)base[i]=b;
            else v[i]=(V){b.x-base[i].x,b.y-base[i].y,b.z-base[i].z};
        }
        if(j>=0)ids[n++]=j;
    }
    for(int j=0;j<n;j++){
        V *x=deriv+j*SAMPLES24;
        for(int k=0;k<=j+1;k++){
            V *y=k<=j?deriv+k*SAMPLES24:err;
            double v=0;
            for(int i=0;i<SAMPLES24;i++)v+=x[i].x*y[i].x+x[i].y*y[i].y+x[i].z*y[i].z;
            matrix[j][k>j?n:k]=v;
        }
    }
    float dx[96];
    fit24(matrix,n,dx,diag);
    diag[2]=(float)n;
    memcpy(p,u,sizeof(float)*96);
    for(int j=0;j<n;j++)p[ids[j]]+=dx[j]*scale24(ids[j]);
    const float stops[]={0,15,50,85,100};
    const int index[]={16,1,2,3,17};
    float fitted[5];
    for(int k=0;k<5;k++)fitted[k]=stops[k]+p[index[k]];
    orderedFive(fitted);
    for(int k=0;k<5;k++)p[index[k]]=fitted[k]-stops[k];
    // Per-pixel predicted contributions (L,a,b) from the two blocks.
    // Expose redundant/cancelling work instead of summing slider positions.
    double remaining=0;
    for(int i=0;i<SAMPLES24;i++){
        V local={0},global={0};
        for(int j=0;j<n;j++){
            int slot=ids[j];
            float t=(p[slot]-u[slot])/scale24(slot);
            V col=deriv[j*SAMPLES24+i];
            V *q=slot>=64&&slot<89?&local:&global;
            q->x+=t*col.x;q->y+=t*col.y;q->z+=t*col.z;
        }
        V e=err[i];
        remaining+=sq(e.x-local.x-global.x)+sq(e.y-local.y-global.y)+sq(e.z-local.z-global.z);
        float m[5];
        weights23(atlas,(i%SIDE24+.5f)/SIDE24,(i/SIDE24+.5f)/SIDE24,toLab(readCube(probe+4*i)).x,m);
        for(int j=0;j<5;j++){
            float *q=diag+29+j*7,k=m[j]/SAMPLES24;
            q[0]+=k*global.x;q[1]+=k*local.x;q[2]+=k*e.x;
            q[3]+=k*(global.x*local.x<0);q[4]+=k*(fabsf(global.x+local.x)>fabsf(e.x));
            q[5]+=k*hypotf(global.y,global.z);q[6]+=k*hypotf(local.y,local.z);
        }
    }
    diag[3]=(float)sqrt(remaining/SAMPLES24);
    ok=finiteVector(p,96)&&finiteVector(diag,64);
release:
    free(u);free(matrix);free(deriv);
    return ok;
}
