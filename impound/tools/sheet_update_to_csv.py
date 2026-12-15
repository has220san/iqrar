# يقارن «استعلام حجز الصميل.xlsx» (ورقة «استعلام معتمد الصميل») بآخر استيراد (vehicles_clean.csv)
# ويُخرج CSV فيه: سيارات جديدة غير موجودة في النظام، وسيارات صار لها تاريخ خروج.
# الاستخدام: python3 sheet_update_to_csv.py sheet.xlsx vehicles_clean.csv out.csv removed.csv
import openpyxl,csv,re,datetime,json,sys,collections,os
sys.path.insert(0,os.path.dirname(os.path.abspath(__file__)))
from excel_archive_to_csv import pdate, s
SITE={'الخمرة':'khumra','الحرازات':'harazat','حجز الادارة ذهبان':'dhahban','الايواء الذكي ذهبان':'dhahban','حجز ذهبان':'dhahban',
      'البلد':'closed','الجزيرة':'closed','الرحاب':'closed'}
def k(x):
    x=s(x).translate(str.maketrans('أإآية','اااىه')).replace('هـ','ه'); x=re.sub(r'\s+',' ',x).strip()
    return '' if x in ('','0','.','-','بدون لوحات','بدون لوحه','بدون لوحة','لايوجد','لا يوجد') else x
def v(x):
    x=re.sub(r'[\s.\-]','',s(x)).upper(); return '' if len(x)<5 or re.fullmatch('0+',x) else x
xlsx,oldcsv,out,removed=sys.argv[1:5]
old=list(csv.DictReader(open(oldcsv,encoding='utf-8-sig')))
idx=collections.defaultdict(list)
for o in old:
    if k(o['plate_raw']): idx['P'+k(o['plate_raw'])].append(o)
    if v(o['vin']): idx['V'+v(o['vin'])].append(o)
wb=openpyxl.load_workbook(xlsx,read_only=True,data_only=True); ws=wb['استعلام معتمد الصميل']
allrows=list(ws.iter_rows(values_only=True)); hdr=allrows[0]
res=[];seen=set();stats=collections.Counter()
for i,r in enumerate(allrows[1:],start=2):
    r=list(r)+[None]*40
    if not any(c not in (None,'') for c in r[1:31]): continue
    pk,vn=k(r[3]),v(r[8])
    m=idx.get('P'+pk) if pk else None
    if not m and vn: m=idx.get('V'+vn)
    seen.update(['P'+pk] if pk else []); seen.update(['V'+vn] if vn else [])
    en,ex=pdate(r[9]),pdate(r[10])
    if m:
        if ex and not any(o['exit_date'] for o in m): kind='exit'
        else: stats['unchanged']+=1; continue
    else: kind='new'
    g=lambda j: s(r[j])
    notes=' | '.join(x for x in [g(12), ('مربع: '+g(13)) if g(13) else '', ('سبب الحجز: '+g(14)) if g(14) else '', ('القسم: '+g(16)) if g(16) else '',
        ('رقم القضية: '+g(18)) if g(18) else '', ('السائق: '+g(22)) if g(22) else '', ('المالك: '+g(26)) if g(26) else '', ('جوال: '+g(27)) if g(27) else ''] if x)
    raw={'sheet':ws.title,'row':i}
    for j,h in enumerate(hdr):
        if j<len(r) and r[j] not in (None,'') and h: raw[s(h)]=s(r[j])
    yr=g(6); yr=yr if re.fullmatch(r'(19[5-9]\d|20[0-2]\d)',yr) else ''
    res.append(dict(kind=kind, sheet_row=i, impound_no=g(1), plate=g(3), vin=g(8), make_model=g(2), color=g(4), model_year=yr,
        vehicle_class=g(7), officer_name=g(19), source_place=g(24), notes=notes, site=SITE.get(g(15),'unassigned'),
        entry_date=en.isoformat() if en else '', exit_date=ex.isoformat() if ex else '', raw=json.dumps(raw,ensure_ascii=False)))
    stats[kind]+=1
with open(out,'w',encoding='utf-8',newline='') as f:
    w=csv.DictWriter(f,fieldnames=list(res[0])); w.writeheader(); w.writerows(res)
gone=[o for o in old if not (('P'+k(o['plate_raw'])) in seen or ('V'+v(o['vin'])) in seen) and not o['exit_date']]
with open(removed,'w',encoding='utf-8-sig',newline='') as f:
    w=csv.writer(f); w.writerow(['رقم الإيواء','اللوحة','الشاص','نوع المركبة','الموقع','تاريخ الدخول'])
    for o in gone: w.writerow([o['impound_no'],o['plate_raw'],o['vin'],o['make_model'],o['site_raw'],o['entry_date']])
print(stats,'removed-from-sheet still inside:',len(gone))
