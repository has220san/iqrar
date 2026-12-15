# يحوّل «ارشيف حجز الصميل.xlsx» إلى CSV للاستيراد في excel_archive_import (يحوّل التواريخ الهجرية إلى ميلادي)
# الاستخدام: pip install openpyxl hijridate && python3 excel_archive_to_csv.py "ارشيف حجز الصميل.xlsx" archive.csv
import openpyxl,re,datetime,json,csv,collections,sys
from hijridate import Hijri
TODAY=datetime.date(2026,12,14)
def s(v):
    if v is None: return ''
    if isinstance(v,float):
        if v.is_integer(): return str(int(v))
        return str(v)
    if isinstance(v,datetime.datetime): return v.date().isoformat()
    return re.sub(r'\s+',' ',str(v)).strip()
def hij(y,m,d):
    for dd in (d,min(d,30),min(d,29)):
        try: return Hijri(y,m,dd).to_gregorian()
        except Exception: pass
    return None
def greg(y,m,d):
    try: return datetime.date(y,m,d)
    except Exception: return None
def ymd(y,m,d):
    if 1380<=y<=1460: return hij(y,m,d)
    if 1990<=y<=2030: return greg(y,m,d)
    return None
bad=collections.Counter()
def pdate(v):
    r=None
    if v is None or v=='': return None
    if isinstance(v,datetime.datetime):
        r = ymd(v.year,v.month,v.day)
    elif isinstance(v,(int,float)):
        n=int(v)
        if 13800000<n<14600000: r=ymd(n//10000,n//100%100,n%100)
        elif 19900000<n<20300000: r=ymd(n//10000,n//100%100,n%100)
        elif 30000<n<47000: r=datetime.date(1899,12,30)+datetime.timedelta(days=n)
    else:
        t=re.sub(r'[^\d]+',' ',str(v).translate(str.maketrans('٠١٢٣٤٥٦٧٨٩','0123456789'))).split()
        if len(t)==1 and len(t[0])==8: t=[t[0][:4],t[0][4:6],t[0][6:]]
        if len(t)>=3:
            a,b,c=int(t[0]),int(t[1]),int(t[2])
            if a>=1000: r=ymd(a,b,c)
            elif c>=1000: r=ymd(c,b,a)
            elif c<100 and a<=31:  # d/m/yy hijri short
                r=ymd(1400+c,b,a) if c>=20 else None
            if r is None and a>=1000 and b>12 and c<=12: r=ymd(a,c,b)
            if r is None and c>=1000 and b>12 and a<=12: r=ymd(c,a,b)
    if r and (r<datetime.date(1995,1,1) or r>TODAY): r=None
    if r is None: bad[str(v)[:12]]+=1
    return r
def normplate(p):
    p=p.strip()
    if p in ('','0','.','-','بدون لوحات','بدون لوحة','بدون لوحه','لايوجد','لا يوجد'): return ''
    p=p.translate(str.maketrans('أإآية','اااىه')).replace('هـ','ه')
    return re.sub(r'\s+',' ',p).strip()
def main():
    SHEETS={
     'ارشفة المعتمد':dict(base=1000000,pri=1,imp=1,make=2,plate=3,color=4,year=6,cls=7,vin=8,entry=9,exit=10,officer=19,place=24,reason=14,dept=16,notes=12,driver=22,owner=26,phone=27),
     'جميع الاحواش':dict(base=2000000,pri=2,imp=None,make=1,plate=2,color=3,year=None,cls=None,vin=4,entry=5,exit=6,officer=16,place=7,reason=9,dept=8,notes=10,driver=11,owner=12,phone=13),
     'ارشيف البرنامج':dict(base=3000000,pri=3,imp=1,make=6,plate=3,color=5,year=4,cls=None,vin=2,entry=9,exit=10,officer=None,place=None,reason=7,dept=8,notes=None,driver=11,owner=None,phone=None),
    }
    wb=openpyxl.load_workbook(sys.argv[1],read_only=True,data_only=True)
    out=[];seen={};stats=collections.Counter()
    for name,m in SHEETS.items():
        rows=list(wb[name].iter_rows(values_only=True)); hdr=rows[0]
        for i,r in enumerate(rows[1:],start=2):
            if not any(c not in (None,'') for c in r): continue
            g=lambda k: s(r[m[k]]) if m[k] is not None and m[k]<len(r) else ''
            plate=g('plate'); vin=g('vin')
            if vin in ('0',) or re.fullmatch(r'0+',vin or 'x'): vin=''
            if not plate and not vin and not g('make'): stats[name+' empty']+=1; continue
            en=pdate(r[m['entry']]); ex=pdate(r[m['exit']]) if m['exit'] is not None and m['exit']<len(r) else None
            pk=normplate(plate)
            key=(pk or 'VIN:'+vin.upper(), en)
            if (pk or vin) and key in seen: stats[name+' dup']+=1; continue
            seen[key]=1
            yr=g('year'); yr=yr if re.fullmatch(r'(19[5-9]\d|20[0-2]\d)',yr) else ''
            notes=' | '.join(x for x in [g('notes'), ('سبب الحجز: '+g('reason')) if g('reason') else '', ('القسم: '+g('dept')) if g('dept') else '', ('السائق: '+g('driver')) if g('driver') else '', ('المالك: '+g('owner')) if g('owner') else '', ('جوال: '+g('phone')) if g('phone') else ''] if x)
            raw={'sheet':name,'row':i}
            for j,h in enumerate(hdr):
                if j<len(r) and r[j] not in (None,''): raw[s(h) or 'col%d'%j]=s(r[j])
            out.append(dict(legacy_row=m['base']+i, impound_no=g('imp'), plate=plate, vin=vin, make_model=g('make'), color=g('color'),
                model_year=yr, vehicle_class=g('cls'), officer_name=g('officer'), source_place=g('place'), notes=notes,
                entry_date=en.isoformat() if en else '', exit_date=ex.isoformat() if ex else '', raw=json.dumps(raw,ensure_ascii=False)))
            stats[name+' ok']+=1
    print(stats); print('bad dates',sum(bad.values()),bad.most_common(15))
    print('no entry',sum(1 for o in out if not o['entry_date']),'no plate',sum(1 for o in out if not o['plate']))
    with open(sys.argv[2],'w',encoding='utf-8',newline='') as f:
        w=csv.DictWriter(f,fieldnames=list(out[0])); w.writeheader(); w.writerows(out)
    print(len(out), min(o['entry_date'] for o in out if o['entry_date']), max(o['entry_date'] for o in out if o['entry_date']))

if __name__=='__main__':
    main()
