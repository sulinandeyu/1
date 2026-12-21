"""Compile the public, photo-free PT-019 layer graph. No user image or fitted parameters.
python scripts/odd20_export.py <library.json> <glassmeter-film-looks.zip>
"""
import hashlib
import json
import sys
import zipfile
from pathlib import Path
import numpy as np
from scipy.interpolate import PchipInterpolator

root = Path(__file__).resolve().parents[1] / "MasterCamera"
resources = root / "ODDResources"
resources.mkdir(exist_ok=True)
graph = json.loads(Path(sys.argv[1]).read_text("utf-8"))
archive = zipfile.ZipFile(sys.argv[2])
catalog, lines, margins = [], [], []
def fmt(x):
    return repr(float(x)) + 'f'
def vec(row):
    return ', '.join(map(fmt,row))
def stops(rows):
    return '(const Knot[]){' + ', '.join('{'+vec(r[:3])+'}' for r in rows) + '}, ' + str(len(rows))
def mask_expr(ops):
    factors = []
    for name, *z in ops:
        if name in ('L','C'):
            factors.append('ramp(m.'+name+', '+vec(z)+')')
        elif name == 'peak' and z[0] == 5:
            factors.append('ramp(m.peak, '+vec(z[1:])+')')
        elif name == 'hue':
            factors.append('ramp(fabsf(remainderf(m.H-'+fmt(z[0])+', 360)), '+vec(z[:0:-1])+')')
        elif name == 'line' and z[0] == z[2]:
            factors.append('ramp(m.y, '+vec(z[1::2])+')')
        else:
            raise ValueError(name)
    return ' * '.join(factors) or '1.0f'

emit = lines.append
for idx,(key, item) in enumerate(graph.items()):
    recipe = item['base']
    assert recipe['canvas']==[1000,1000]
    film, digest, packed, margin = None, None, None, 0
    emit(f'case {idx}: {{ // {key}')
    if 'peak' in json.dumps(recipe['masks']):
        margin = 20
        emit('    peak(t);')
    lab = False
    for num, (_, zone, action, arg) in enumerate(recipe['layers']):
        if lab != (action == 'lab'):
            lab = not lab
            emit('    convert(t, '+('1' if lab else '0')+');')
        if zone:
            emit('    for (int i=0; i<t.n; ++i) {')
            emit('        Mask m=t.mask[i];')
            emit('        t.weight[i]='+mask_expr(recipe['masks'][zone])+';')
            emit('    }')
        weight = 't.weight[i]' if zone else '1.0f'
        def loop(expr):
            emit('    for (int i=0; i<t.n; ++i) '+expr.replace('$','t.p[i]').replace('@',weight)+';')
        if action=='blend':
            mode, rgb, amount = arg
            gain = fmt(amount) + (' + p[0]' if num==0 else '')
            loop('$=blend($, '+mode.upper()+', (V){'+vec([x/255 for x in rgb])+'}, ('+gain+')*@)')
        elif action=='wheel':
            assert not zone and all(k[3]==0 for k in arg)
            loop('$=wheel($, '+stops(arg)+')')
        elif action=='film':
            film, amount = arg
            name, = [s for s in archive.namelist() if s.endswith('/cube-srgb-33/'+film+'.cube')]
            raw = archive.read(name)
            digest = hashlib.sha256(raw).hexdigest()
            assert digest == item['film_sha256'][film]
            lut = np.loadtxt([s for s in raw.decode().splitlines() if s and s[0] in '-.0123456789'],dtype='<f4')
            assert lut.shape==(33**3,3) and np.isfinite(lut).all()
            packed = hashlib.sha256(lut.tobytes()).hexdigest()
            lut.tofile(resources/(film+'.bin'))
            loop('$=mix($, cube($,table), '+fmt(amount)+'*@)')
        elif action=='linear':
            assert list(arg)==['gains'] and not zone
            loop('$=gains($, (V){'+vec(arg['gains'])+'})')
        elif action=='lab':
            for op,a in arg.items():
                if op=='curve':
                    assert not zone
                    x,y=zip(*a)
                    coefs=PchipInterpolator(x,y).c.T
                    emit('    static const Segment segments[]={')
                    for start,end,c in zip(x,x[1:],coefs):
                        emit('        {'+vec([start,end,*c])+'},')
                    emit('    };')
                    loop('$.x=curve($.x,segments,'+str(len(coefs))+')')
                elif op=='grade':
                    assert not zone
                    loop('$=grade($, '+stops(a)+')')
                elif op=='contrast':
                    loop('$.x+=($.x-'+fmt(a[0])+')*'+fmt(a[1]/100)+'*@')
                elif op=='light':
                    loop('$.x+='+fmt(a)+'*@')
                elif op=='density':
                    loop('$=density($, 1.0f+'+fmt(a/100)+'*@)')
                elif op=='rotate':
                    loop('$=rotate($, '+fmt(np.deg2rad(a))+'*@)')
                elif op in ('band','texture','clarity'):
                    f,s,b,u,g = a if op=='band' else ((0,0,*a[:1],0,a[1]) if op=='texture' else (a[0],0,a[1],0,a[2]))
                    margin += int(2*b if u else round(4*b))
                    emit('    detail(t, '+vec([f,s,b,u,g/100])+', '+('t.weight' if zone else 'NULL')+');')
                else:
                    raise ValueError(op)
                emit('    mark(t,1,'+('t.weight' if zone else 'NULL')+');')
        else:
            raise ValueError(action)
        if not lab:
            emit('    mark(t,0,'+('t.weight' if zone else 'NULL')+');')
    emit('    return '+str(int(lab))+';\n}')
    margins.append(max(margin,0))
    catalog.append(dict(id=idx,key=key,title=item['title'],film=film,sourceSHA256=digest,sha256=packed,base=recipe))
assert len(catalog)==12
inc = '// Generated by scripts/odd20_export.py. Do not edit by hand.\n'
inc += 'static const int margins[]={'+', '.join(map(str,margins))+'};\n'
inc += 'static int layers(Tile t, int style, const float *table, const float *p) {\n    switch(style) {\n'
inc += '\n'.join(lines)+'\n    default: return -1;\n    }\n}\n'
(root/'ImageEngine'/'ODDStyles.inc').write_text(inc,encoding='utf8')
(resources/'catalog.json').write_text(json.dumps(catalog,ensure_ascii=False,indent=2),encoding='utf8')
