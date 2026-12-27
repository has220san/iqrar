/* قراءة لوحة المركبة داخل الجهاز. الصورة لا تُرسل إلى أي خادم ولا تُحفظ.
   PlateReader.read(canvas) ← Promise({digits, letters, found})
   letters بالعربية بترتيب القراءة من اليمين. النص الفارغ يعني أن الجزء لم يُقرأ.
   النموذجان (رخصة MIT، انظر LICENSE.txt): الأول يحدد مكان اللوحة، والثاني يقرأ سطرها الإنجليزي السفلي. */
(function(){
  var ORT = 'https://cdn.jsdelivr.net/npm/onnxruntime-web@1.20.1/dist/';
  var BASE = document.currentScript.src.replace(/[^\/]*$/, '');
  var CACHE = 'plate-models-v1';
  var AB = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_', DET = 384, RW = 128, RH = 64;
  var AR = {A:'ا',B:'ب',J:'ح',D:'د',R:'ر',S:'س',X:'ص',T:'ط',E:'ع',G:'ق',K:'ك',L:'ل',Z:'م',N:'ن',H:'ه',U:'و',V:'ى'};
  var loading = null;

  function script(url){
    return new Promise(function(ok, bad){ var s = document.createElement('script'); s.src = url; s.onload = ok;
      s.onerror = function(){ s.remove(); bad(new Error('تعذّر تحميل قارئ اللوحات')); }; document.head.appendChild(s); });
  }
  /* يُنزَّل النموذج مرة واحدة ويبقى في ذاكرة المتصفح */
  function model(name){
    var url = BASE + name;
    function net(){ return fetch(url).then(function(r){ if(!r.ok) throw new Error('تعذّر تحميل قارئ اللوحات'); return r; }); }
    if(!window.caches) return net().then(function(r){ return r.arrayBuffer(); });
    return caches.open(CACHE).then(function(c){
      return c.match(url).then(function(hit){
        return hit || net().then(function(r){ return c.put(url, r.clone()).catch(function(){}).then(function(){ return r; }); });
      });
    }, net).then(function(r){ return r.arrayBuffer(); });
  }
  function load(){
    if(loading) return loading;
    loading = (window.ort ? Promise.resolve() : script(ORT + 'ort.wasm.min.js')).then(function(){
      ort.env.wasm.wasmPaths = ORT; ort.env.wasm.numThreads = 1; ort.env.logLevel = 'error';
      return Promise.all(['plate-detect.onnx','plate-read.onnx'].map(function(n){
        return model(n).then(function(b){ return ort.InferenceSession.create(new Uint8Array(b), {executionProviders:['wasm'], logSeverityLevel:3}); }); }));
    }).then(function(s){ return {det:s[0], ocr:s[1]}; });
    loading.catch(function(){ loading = null; });   // فشل التحميل: يُعاد في الصورة التالية
    return loading;
  }

  function pixels(src, x, y, w, h, tw, th, pad){
    var c = document.createElement('canvas'); c.width = tw; c.height = th;
    var g = c.getContext('2d', {willReadFrequently:true}); g.imageSmoothingQuality = 'high';
    if(pad){ g.fillStyle = 'rgb(114,114,114)'; g.fillRect(0, 0, tw, th); g.drawImage(src, x, y, w, h, pad.x, pad.y, pad.w, pad.h); }
    else g.drawImage(src, x, y, w, h, 0, 0, tw, th);
    return g.getImageData(0, 0, tw, th).data;
  }
  /* أوضح لوحة في الجزء المطلوب من الصورة */
  function detect(ses, src, x, y, w, h){
    var k = Math.min(DET/w, DET/h), pad = {w:Math.round(w*k), h:Math.round(h*k)};
    pad.x = Math.round((DET-pad.w)/2); pad.y = Math.round((DET-pad.h)/2);
    var d = pixels(src, x, y, w, h, DET, DET, pad), n = DET*DET, f = new Float32Array(3*n);
    for(var i=0;i<n;i++){ f[i] = d[i*4]/255; f[n+i] = d[i*4+1]/255; f[2*n+i] = d[i*4+2]/255; }
    var feed = {}; feed[ses.inputNames[0]] = new ort.Tensor('float32', f, [1,3,DET,DET]);
    return ses.run(feed).then(function(o){
      var r = o[ses.outputNames[0]].data, best = null;
      for(var j=0;j+6<r.length;j+=7) if(!best || r[j+6] > best.score)
        best = {score:r[j+6], x0:x+(r[j+1]-pad.x)/k, y0:y+(r[j+2]-pad.y)/k, x1:x+(r[j+3]-pad.x)/k, y1:y+(r[j+4]-pad.y)/k};
      return best && best.score >= 0.3 && best.x1 > best.x0 && best.y1 > best.y0 ? best : null;
    });
  }
  function top(votes){ var k = Object.keys(votes); return k.length ? k.reduce(function(a, b){ return votes[b] > votes[a] ? b : a; }) : ''; }
  /* السطر السفلي يُقرأ بعدة قصّات متقاربة، والنتيجة ما اتفقت عليه أغلبها */
  function recognise(ses, src, b){
    var cuts = [], w = b.x1-b.x0, h = b.y1-b.y0;
    [0.38,0.44,0.5].forEach(function(t){ [0,0.08].forEach(function(r){ cuts.push([t, r]); }); });
    var one = RW*RH, a = new Uint8Array(cuts.length*one*3);
    cuts.forEach(function(c, n){
      var d = pixels(src, b.x0, b.y0+h*c[0], w*(1-c[1]), h*(1-c[0]), RW, RH);
      for(var i=0;i<one;i++) for(var ch=0;ch<3;ch++) a[(n*one+i)*3+ch] = d[i*4+ch];
    });
    var feed = {}; feed[ses.inputNames[0]] = new ort.Tensor('uint8', a, [cuts.length,RH,RW,3]);
    return ses.run(feed).then(function(o){
      var p = o[ses.outputNames[0]].data, N = AB.length, slots = p.length/cuts.length/N, dg = {}, lt = {};
      cuts.forEach(function(_, n){
        var txt = '', conf = 0;
        for(var s=0;s<slots;s++){ var m = 0, at = (n*slots+s)*N; for(var c=1;c<N;c++) if(p[at+c] > p[at+m]) m = c; conf += p[at+m]/slots; txt += AB[m]; }
        txt = txt.replace(/_/g, '');
        var g = /^([0-9OQI]{1,4})([A-Z]{3})/.exec(txt);
        if(g){
          var ds = g[1].replace(/[OQ]/g, '0').replace(/I/g, '1'); dg[ds] = (dg[ds]||0) + conf*2;
          if(g[2].split('').every(function(z){ return AR[z]; })) lt[g[2]] = (lt[g[2]]||0) + conf;
        } else if((g = /\d{2,4}/.exec(txt))) dg[g[0]] = (dg[g[0]]||0) + conf*0.6;
      });
      /* الإنجليزي يُكتب من اليسار، ومقابله العربي يُقرأ من اليمين */
      return {digits:top(dg), letters:top(lt).split('').reverse().map(function(z){ return AR[z]; }).join(' '), found:true};
    });
  }
  function read(src){
    var W = src.width, H = src.height;
    return load().then(function(m){
      return detect(m.det, src, 0, 0, W, H)
        .then(function(b){ return b || detect(m.det, src, W*0.2, H*0.2, W*0.6, H*0.6); })   // لوحة بعيدة: نقرّب وسط الصورة
        .then(function(b){ return b ? recognise(m.ocr, src, b) : {digits:'', letters:'', found:false}; });
    });
  }
  window.PlateReader = {load:load, read:read};
})();
