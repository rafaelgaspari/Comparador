import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

// ---------------------------------------------------------------------------
// Configuração
// ---------------------------------------------------------------------------

const String kUserAgent =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36';

String _enc(String q) => Uri.encodeQueryComponent(q);

class Store {
  final String id;
  final String name;
  final Color color;

  /// vtex = sites FastStore/VTEX (Atacadão, Pague Menos)
  /// goodbom = Mercafacil
  /// generic = detecção genérica de cards com preço (Tenda)
  final String mode;
  final String home;
  final String Function(String query) searchUrl;

  const Store({
    required this.id,
    required this.name,
    required this.color,
    required this.mode,
    required this.home,
    required this.searchUrl,
  });

  /// Sites em que o preço depende de CEP/loja escolhidos no próprio site.
  bool get needsLocation => mode == 'vtex';

  /// Ícone do site (favicon), servido pelo Google.
  String get logoUrl =>
      'https://www.google.com/s2/favicons?domain=${Uri.parse(home).host}&sz=128';
}

final List<Store> kStores = [
  Store(
    id: 'goodbom',
    name: 'Good Bom',
    color: const Color(0xFF2E7D32),
    mode: 'goodbom',
    home: 'https://www.goodbom.com.br/goodbom-mogi-mirim-sp',
    searchUrl: (q) =>
        'https://www.goodbom.com.br/goodbom-mogi-mirim-sp/busca?q=${_enc(q)}',
  ),
  Store(
    id: 'tenda',
    name: 'Tenda',
    color: const Color(0xFF1E3469),
    mode: 'generic',
    home: 'https://www.tendaatacado.com.br/',
    searchUrl: (q) => 'https://www.tendaatacado.com.br/busca?q=${_enc(q)}',
  ),
  Store(
    id: 'atacadao',
    name: 'Atacadão',
    color: const Color(0xFFE65100),
    mode: 'vtex',
    home: 'https://www.atacadao.com.br/',
    searchUrl: (q) =>
        'https://www.atacadao.com.br/s?q=${_enc(q)}&sort=score_desc&page=0',
  ),
  Store(
    id: 'paguemenos',
    name: 'Pague Menos',
    color: const Color(0xFFC62828),
    mode: 'vtex',
    home: 'https://www.superpaguemenos.com.br/',
    searchUrl: (q) =>
        'https://www.superpaguemenos.com.br/s?q=${_enc(q)}&sort=score_desc&page=0',
  ),
];

// ---------------------------------------------------------------------------
// Modelos
// ---------------------------------------------------------------------------

String brl(double v) => 'R\$ ${v.toStringAsFixed(2).replaceAll('.', ',')}';

final RegExp kPriceRe = RegExp(r'R\$\s*(\d{1,3}(?:\.\d{3})*|\d+),(\d{2})');

List<double> findPrices(String t) => kPriceRe
    .allMatches(t)
    .map((m) => double.parse('${m.group(1)!.replaceAll('.', '')}.${m.group(2)}'))
    .toList();

class UnitInfo {
  final double value; // preço por kg ou L
  final String label; // 'kg' ou 'L'
  const UnitInfo(this.value, this.label);
}

UnitInfo? unitInfo(String name, double price) {
  final n = name.toLowerCase();
  final re = RegExp(
      r'(?:(\d+)\s*x\s*)?(\d+(?:[.,]\d+)?)\s*(kg|gr|g|ml|litros?|lt|l)\b');
  final m = re.firstMatch(n);
  if (m == null) return null;
  var qty = double.tryParse(m.group(2)!.replaceAll(',', '.'));
  if (qty == null || qty <= 0) return null;
  if (m.group(1) != null) qty *= double.parse(m.group(1)!);
  final u = m.group(3)!;
  double base;
  String label;
  if (u == 'kg') {
    base = qty;
    label = 'kg';
  } else if (u == 'g' || u == 'gr') {
    base = qty / 1000;
    label = 'kg';
  } else if (u == 'ml') {
    base = qty / 1000;
    label = 'L';
  } else {
    base = qty;
    label = 'L';
  }
  if (base <= 0) return null;
  return UnitInfo(price / base, label);
}

class Item {
  final Store store;
  final String name;
  final double price;
  final double? oldPrice;
  final String url;
  final List<String> extra;
  final String raw;
  final String? img;
  final bool unavailable;
  late final UnitInfo? unit = unitInfo(name, price);

  Item({
    required this.store,
    required this.name,
    required this.price,
    required this.url,
    this.oldPrice,
    this.extra = const [],
    this.raw = '',
    this.img,
    this.unavailable = false,
  });

  static Item? fromJson(Store s, Map j) {
    final name = (j['name'] ?? '').toString().trim();
    final price = (j['price'] as num?)?.toDouble();
    if (name.isEmpty || price == null || price <= 0) return null;
    return Item(
      store: s,
      name: name,
      price: price,
      oldPrice: (j['old'] as num?)?.toDouble(),
      url: (j['url'] ?? '').toString(),
      extra: ((j['extra'] as List?) ?? []).map((e) => e.toString()).toList(),
      raw: (j['raw'] ?? '').toString(),
      img: j['img']?.toString(),
      unavailable: j['unavail'] == true,
    );
  }
}

enum Phase { idle, loading, ok, empty, error, blocked }

class StoreResult {
  final Phase phase;
  final List<Item> items;
  final String message;
  final String? cep;
  final int ms;
  final String debug;
  final String note;

  const StoreResult({
    this.phase = Phase.idle,
    this.items = const [],
    this.message = '',
    this.cep,
    this.ms = 0,
    this.debug = '',
    this.note = '',
  });
}

// ---------------------------------------------------------------------------
// Good Bom: requisição direta + leitura do HTML
// ---------------------------------------------------------------------------

String _joinText(dom.Node root) {
  final b = StringBuffer();
  void walk(dom.Node x) {
    if (x is dom.Text) {
      b.write(' ${x.text} ');
    } else {
      for (final c in x.nodes) {
        walk(c);
      }
    }
  }

  walk(root);
  return b.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
}

Future<List<Item>> fetchGoodBom(Store s, String q) async {
  final uri = Uri.parse(s.searchUrl(q));
  final r = await http.get(uri, headers: {
    'User-Agent': kUserAgent,
    'Accept': 'text/html,application/xhtml+xml',
    'Accept-Language': 'pt-BR,pt;q=0.9',
  }).timeout(const Duration(seconds: 15));
  if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
  final body = utf8.decode(r.bodyBytes, allowMalformed: true);
  final doc = html_parser.parse(body);
  final out = <Item>[];
  final seen = <String>{};
  for (final a in doc.querySelectorAll('a')) {
    final href = a.attributes['href'] ?? '';
    if (!href.contains('/produto/')) continue;
    final url = uri.resolve(href).toString();
    if (!seen.add(url)) continue;
    final text = _joinText(a);
    final prices = findPrices(text).where((p) => p > 0).toList();
    if (prices.isEmpty) continue;

    String name;
    final addIdx = text.indexOf(' Add ');
    if (addIdx >= 0) {
      name = text.substring(addIdx + 5);
    } else {
      name = text;
    }
    final rIdx = name.indexOf('R\$');
    if (rIdx > 0) name = name.substring(0, rIdx);
    name = name
        .replaceAll(RegExp(r'\+\d+'), ' ')
        .replaceAll('Clube Oferta do clube', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (name.isEmpty) {
      name = (a.attributes['title'] ?? '').trim();
    }
    if (name.isEmpty) {
      final segs = Uri.parse(url).pathSegments.where((e) => e.isNotEmpty);
      name = segs.isEmpty ? 'Produto' : segs.last.replaceAll('-', ' ');
    }
    final price = prices.first;
    final old = (prices.length > 1 && prices[1] > price) ? prices[1] : null;
    final src = a.querySelector('img')?.attributes['src'];
    out.add(Item(
      store: s,
      name: name,
      price: price,
      oldPrice: old,
      url: url,
      raw: text.length > 160 ? text.substring(0, 160) : text,
      img: src == null ? null : uri.resolve(src).toString(),
    ));
    if (out.length >= 40) break;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Leitura via WebView invisível (Atacadão, Pague Menos, Tenda e reserva do Good Bom)
// ---------------------------------------------------------------------------

const String _jsTemplate = r'''
(function(){
try{
var MODE='__MODE__';
function norm(s){return (s||'').replace(/\s+/g,' ').trim();}
function prices(t){var out=[],m,re=/R\$\s*(\d{1,3}(?:\.\d{3})*|\d+),(\d{2})/g;while((m=re.exec(t||''))){out.push(parseFloat(m[1].replace(/\./g,'')+'.'+m[2]));}return out;}
function hasPrice(t){var p=prices(t);for(var i=0;i<p.length;i++){if(p[i]>0)return true;}return false;}
function imgUrl(root){
  var out='';
  var imgs=root.querySelectorAll('img');
  for(var i=0;i<imgs.length&&!out;i++){
    var im=imgs[i];
    try{var w=im.getBoundingClientRect().width;if(w>0&&w<30)continue;}catch(e){}
    var c=[im.currentSrc,im.getAttribute('src'),im.getAttribute('data-src'),im.getAttribute('data-lazy-src'),im.getAttribute('data-original')];
    var ss=im.getAttribute('srcset')||im.getAttribute('data-srcset');
    if(ss)c.push(ss.split(',')[0].trim().split(' ')[0]);
    for(var j=0;j<c.length&&!out;j++){
      var v=c[j];
      if(v&&v.indexOf('data:')!==0){try{out=new URL(v,location.href).href;}catch(e){}}
    }
  }
  if(!out){
    var so=root.querySelector('source[srcset]');
    if(so){var v2=(so.getAttribute('srcset')||'').split(',')[0].trim().split(' ')[0];if(v2){try{out=new URL(v2,location.href).href;}catch(e){}}}
  }
  if(!out){
    var bg=root.querySelector('[style*="background-image"]');
    if(bg){var mm=(bg.getAttribute('style')||'').match(/url\(["']?([^"')]+)["']?\)/);if(mm){try{out=new URL(mm[1],location.href).href;}catch(e){}}}
  }
  return out;
}
function cardImg(found){
  var u=imgUrl(found);
  var up=found.parentElement;
  for(var i=0;!u&&i<3&&up&&up!==document.body;i++){
    var ks={},n=0;
    [].forEach.call(up.querySelectorAll('a[href]'),function(x){if(!isProd(x))return;var kk=key(x);if(!ks[kk]){ks[kk]=1;n++;}});
    if(n>1)break;
    u=imgUrl(up);
    up=up.parentElement;
  }
  if(!u){
    var els=found.querySelectorAll('*');
    for(var j=0;j<els.length&&!u;j++){
      try{
        var bi=getComputedStyle(els[j]).backgroundImage;
        var mm=bi&&bi.match(/url\(["']?([^"')]+)["']?\)/);
        if(mm&&mm[1].indexOf('data:')!==0)u=new URL(mm[1],location.href).href;
      }catch(e){}
    }
  }
  return u;
}
try{[].forEach.call(document.querySelectorAll('img[loading="lazy"]'),function(i){i.loading='eager';});}catch(e){}
function key(a){try{var u=new URL(a.href,location.href);return u.origin+u.pathname;}catch(e){return a.href;}}
function isProd(a){
  var k=key(a);
  if(MODE==='vtex')return /\/p$/.test(k);
  if(MODE==='goodbom')return k.indexOf('/produto/')>-1;
  if(a.href.indexOf('javascript:')===0)return false;
  if(k===location.origin+'/'||k===location.origin+location.pathname)return false;
  return true;
}
var links=[].slice.call(document.querySelectorAll('a[href]')).filter(function(a){
  if(a.closest&&a.closest('header,nav,footer'))return false;
  return isProd(a);
});
var items=[],seenEl=[],seenKey={},sample='';
links.forEach(function(a){
  if(items.length>=40)return;
  var k=key(a);
  if(seenKey[k])return;
  var el=a,found=null;
  for(var i=0;i<8&&el&&el!==document.body;i++){
    if(hasPrice(el.textContent)){found=el;break;}
    el=el.parentElement;
  }
  if(!found||seenEl.indexOf(found)>-1)return;
  var keys={},n=0;
  [].forEach.call(found.querySelectorAll('a[href]'),function(x){
    if(!isProd(x))return;
    var kk=key(x);
    if(!keys[kk]){keys[kk]=1;n++;}
  });
  if(n>(MODE==='generic'?2:1))return;
  if(MODE==='generic'&&(found.textContent||'').length>500)return;
  seenEl.push(found);
  seenKey[k]=1;

  var leaves=[].filter.call(found.querySelectorAll('*'),function(d){
    if(!hasPrice(d.textContent))return false;
    for(var c=d.firstElementChild;c;c=c.nextElementSibling){if(hasPrice(c.textContent))return false;}
    return true;
  });
  var live=[],old=[];
  leaves.forEach(function(d){
    var ps=prices(d.textContent).filter(function(p){return p>0;});
    if(!ps.length)return;
    var struck=false;
    try{
      var e=d;
      while(e&&e!==found.parentElement){
        var cs=getComputedStyle(e);
        var td=(cs.textDecorationLine||'')+' '+(cs.textDecoration||'');
        if(td.indexOf('line-through')>-1||e.tagName==='S'||e.tagName==='DEL'){struck=true;break;}
        e=e.parentElement;
      }
    }catch(x){}
    var ctxEl=(d.parentElement&&d.parentElement!==found)?d.parentElement:d;
    var ctx=norm(ctxEl.innerText||ctxEl.textContent).slice(0,70);
    (struck?old:live).push({p:ps[0],ctx:ctx});
  });

  var price=0;
  var sel=found.querySelector('[data-fs-price-variant="selling"]');
  if(sel){var sp=prices(sel.textContent);if(sp.length)price=sp[0];}
  if(!price&&live.length)price=live[0].p;
  if(!price&&old.length)price=old[0].p;
  if(!price){var ap=prices(found.textContent).filter(function(x){return x>0;});if(ap.length)price=ap[0];}
  if(!price)return;

  var txt=norm(found.innerText||found.textContent);
  var oldP=old.length?old[0].p:null;
  var extra=[],seenP=[price];
  live.forEach(function(x){
    if(seenP.indexOf(x.p)<0&&extra.length<3){seenP.push(x.p);extra.push(x.ctx);}
  });
  function num(i,d){return parseFloat(i.replace(/\./g,'')+'.'+d);}
  var tm=txt.match(/a partir de\s*(\d+)\s*unid\w*\.?\s*R\$\s*(\d{1,3}(?:\.\d{3})*|\d+),(\d{2})/i);
  var um=txt.match(/ou\s*R\$\s*(\d{1,3}(?:\.\d{3})*|\d+),(\d{2})\s*\/\s*cada/i);
  if(tm&&um&&num(um[1],um[2])>0){
    price=num(um[1],um[2]);
    extra=['A partir de '+tm[1]+' un: R$ '+num(tm[2],tm[3]).toFixed(2).replace('.',',')];
    oldP=null;
  }else if(live.length>=2&&/\d+\s*%\s*(off|de desconto)|-\s*\d+\s*%/i.test(txt)){
    var dp=[];
    live.forEach(function(x){if(dp.indexOf(x.p)<0)dp.push(x.p);});
    if(dp.length>=2){
      var lo=Math.min(dp[0],dp[1]),hi=Math.max(dp[0],dp[1]);
      price=lo;oldP=hi;extra=[];
    }
  }
  var fmt=function(v){return v.toFixed(2).replace('.',',');};
  var cm=txt.match(/cart[a\u00e3]o\s*tenda\s*R\$\s*(\d{1,3}(?:\.\d{3})*|\d+),(\d{2})/i);
  var qm=txt.match(/a partir de\s*(\d+)\s*unidades?\s*R\$\s*(\d{1,3}(?:\.\d{3})*|\d+),(\d{2})/i);
  if((cm||qm)&&!(tm&&um)){
    extra=[];
    if(cm)extra.push('No Cart\u00e3o Tenda: R$ '+fmt(num(cm[1],cm[2])));
    if(qm)extra.push('A partir de '+qm[1]+' un: R$ '+fmt(num(qm[2],qm[3])));
  }
  var unavail=/indispon[i\u00ed]vel|esgotad|sem estoque/i.test(txt);

  var name='';
  var t=found.querySelector('[data-fs-product-card-title],h1,h2,h3,h4,[class*="title" i],[class*="name" i]');
  if(t)name=norm(t.textContent);
  if(!name||hasPrice(name))name=norm(a.getAttribute('title')||a.getAttribute('aria-label')||'');
  if(!name||hasPrice(name)){var im=found.querySelector('img[alt]');if(im)name=norm(im.alt);}
  if(!name||hasPrice(name)){
    var at=norm(a.textContent);
    if(at.length>5&&!hasPrice(at))name=at;
  }
  if(!name||hasPrice(name)){
    var lines=(found.innerText||'').split('\n').map(function(l){return norm(l.replace(/R\$\s*[\d.]+,\d{2}/g,' '));}).filter(function(l){return l.length>8&&l.length<130;});
    lines.sort(function(x,y){return y.length-x.length;});
    name=lines[0]||'';
  }
  if(!name)return;
  var im=cardImg(found);
  if(!items.length&&!im){sample=(found.parentElement||found).outerHTML.replace(/<svg[\s\S]*?<\/svg>/gi,'<svg/>').replace(/\s+/g,' ').slice(0,1500);}
  items.push({
    name:name.slice(0,140),
    url:a.href,
    price:price,
    old:oldP,
    unavail:unavail,
    extra:extra,
    raw:norm(found.innerText||found.textContent).slice(0,160),
    img:im
  });
});
var m=((document.body&&document.body.innerText)||'').match(/\b\d{5}-?\d{3}\b/);
var bodyText=(document.body&&document.body.innerText)||'';
var noRes=/nenhum (produto|resultado)|n[ãa]o encontramos|0 produtos? encontrad/i.test(bodyText);
var withImg=items.filter(function(x){return x.img;}).length;
return JSON.stringify({items:items,withImg:withImg,sample:sample,cep:m?m[0]:'',url:location.href,title:document.title,noRes:noRes,links:links.length});
}catch(e){
return JSON.stringify({items:[],err:String(e),title:'',url:'',cep:''});
}
})()
''';

dynamic decodeJsResult(Object res) {
  dynamic d = res;
  for (var i = 0; i < 3; i++) {
    if (d is String) {
      try {
        d = jsonDecode(d);
      } catch (_) {
        return null;
      }
    } else {
      break;
    }
  }
  return d;
}

class ScrapeResult {
  final List<Item> items;
  final String? cep;
  final String title;
  final String url;
  final bool blocked;
  final bool noRes;
  final int links;
  final int withImg;
  final String sample;
  const ScrapeResult({
    required this.items,
    this.cep,
    this.title = '',
    this.url = '',
    this.blocked = false,
    this.noRes = false,
    this.links = 0,
    this.withImg = 0,
    this.sample = '',
  });
}

class WebScraper {
  final Store store;
  late final WebViewController controller;
  Completer<void>? _loaded;
  String? _navError;
  int _gen = 0;

  WebScraper(this.store) {
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(kUserAgent)
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          final c = _loaded;
          if (c != null && !c.isCompleted) c.complete();
        },
        onWebResourceError: (e) {
          if (e.isForMainFrame == true) {
            _navError = e.description;
            final c = _loaded;
            if (c != null && !c.isCompleted) c.complete();
          }
        },
      ));
  }

  /// Retorna null se uma busca mais nova substituiu esta.
  Future<ScrapeResult?> search(String q) async {
    final my = ++_gen;
    _navError = null;
    _loaded = Completer<void>();
    await controller.loadRequest(Uri.parse(store.searchUrl(q)));
    await _loaded!.future.timeout(const Duration(seconds: 14), onTimeout: () {});
    if (my != _gen) return null;
    if (_navError != null) throw Exception('Falha ao carregar o site: $_navError');

    final started = DateTime.now();
    final end = started.add(const Duration(seconds: 12));
    ScrapeResult last = const ScrapeResult(items: []);
    var lastCount = -1;
    var stable = 0;
    while (DateTime.now().isBefore(end)) {
      await Future.delayed(const Duration(milliseconds: 450));
      if (my != _gen) return null;
      final r = await _extract();
      if (r == null) continue;
      last = r;
      if (r.blocked) break;
      if (r.items.isNotEmpty) {
        if (r.items.length == lastCount) {
          stable++;
        } else {
          stable = 0;
        }
        lastCount = r.items.length;
        if (stable >= 1) break;
      } else if (r.noRes &&
          DateTime.now().difference(started).inSeconds >= 4) {
        break;
      }
    }
    return last;
  }

  Future<ScrapeResult?> _extract() async {
    try {
      final res = await controller
          .runJavaScriptReturningResult(_jsTemplate.replaceAll('__MODE__', store.mode));
      final d = decodeJsResult(res);
      if (d is! Map) return null;
      final items = <Item>[];
      for (final j in ((d['items'] as List?) ?? [])) {
        if (j is Map) {
          final it = Item.fromJson(store, j);
          if (it != null) items.add(it);
        }
      }
      final title = (d['title'] ?? '').toString();
      final blockedTitle = RegExp(
              r'just a moment|attention required|access denied|acesso negado|verifying',
              caseSensitive: false)
          .hasMatch(title);
      return ScrapeResult(
        items: items,
        cep: (d['cep'] ?? '').toString(),
        title: title,
        url: (d['url'] ?? '').toString(),
        blocked: blockedTitle && items.isEmpty,
        noRes: d['noRes'] == true,
        links: (d['links'] as num?)?.toInt() ?? 0,
        withImg: (d['withImg'] as num?)?.toInt() ?? 0,
        sample: (d['sample'] ?? '').toString(),
      );
    } catch (_) {
      return null;
    }
  }
}

// ---------------------------------------------------------------------------
// Código de barras -> nome do produto (Open Food Facts), usado só como reserva
// ---------------------------------------------------------------------------

Future<String?> lookupEanName(String ean) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final cached = prefs.getString('ean_name_v2_$ean');
    if (cached != null && cached.trim().isNotEmpty) return cached;
    final r = await http.get(
      Uri.parse(
          'https://world.openfoodfacts.org/api/v2/product/$ean.json?fields=product_name,brands,quantity'),
      headers: {'User-Agent': 'Pechincheiro/1.0'},
    ).timeout(const Duration(seconds: 8));
    if (r.statusCode != 200) return null;
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    if (j is! Map || j['status'] != 1) return null;
    final p = j['product'];
    if (p is! Map) return null;
    final name = (p['product_name'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    final brand = (p['brands'] ?? '').toString().split(',').first.trim();
    final quantity = (p['quantity'] ?? '').toString().trim();
    final parts = <String>[name];
    if (brand.isNotEmpty && !_norm(name).contains(_norm(brand))) parts.add(brand);
    if (quantity.isNotEmpty && !_norm(name).contains(_norm(quantity))) {
      parts.add(quantity);
    }
    final result = parts.join(' ');
    await prefs.setString('ean_name_v2_$ean', result);
    return result;
  } catch (_) {
    return null;
  }
}

// ---------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Relevância: esconde o que não tem relação com o que foi digitado
// ---------------------------------------------------------------------------

String _norm(String s) {
  const from = 'áàâãäéèêëíìîïóòôõöúùûüçñ';
  const to = 'aaaaaeeeeiiiiooooouuuucn';
  final b = StringBuffer();
  for (final ch in s.toLowerCase().split('')) {
    final i = from.indexOf(ch);
    b.write(i >= 0 ? to[i] : ch);
  }
  return b.toString().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
}

const Set<String> _stopWords = {
  'de', 'da', 'do', 'das', 'dos', 'com', 'e', 'para', 'a', 'o', 'em', 'un',
  'und', 'unid', 'unidade', 'unidades', 'litro', 'litros', 'quilo', 'quilos',
  'kg', 'g', 'gr', 'l', 'lt', 'ml',
};

bool _isCode(String q) => RegExp(r'^\d{6,}$').hasMatch(q.trim());

/// Valida o dígito verificador de GTIN-8, UPC-A, EAN-13 e GTIN-14.
bool _validGtin(String code) {
  if (![8, 12, 13, 14].contains(code.length) ||
      !RegExp(r'^\d+$').hasMatch(code)) {
    return false;
  }
  var sum = 0;
  var weight = 3;
  for (var i = code.length - 2; i >= 0; i--) {
    sum += int.parse(code[i]) * weight;
    weight = weight == 3 ? 1 : 3;
  }
  final check = (10 - (sum % 10)) % 10;
  return check == int.parse(code[code.length - 1]);
}

/// Converte UPC-E em UPC-A para que a pesquisa use o código mais aceito.
String? _expandUpcE(String code) {
  if (code.length != 8 || !RegExp(r'^\d+$').hasMatch(code)) return null;
  final ns = code[0];
  final d = code.substring(1, 7);
  final check = code[7];
  final last = d[5];
  late String body;
  if ('012'.contains(last)) {
    body = '$ns${d.substring(0, 2)}${last}0000${d.substring(2, 5)}';
  } else if (last == '3') {
    body = '$ns${d.substring(0, 3)}00000${d.substring(3, 5)}';
  } else if (last == '4') {
    body = '$ns${d.substring(0, 4)}00000${d[4]}';
  } else {
    body = '$ns${d.substring(0, 5)}0000$last';
  }
  final upcA = '$body$check';
  return _validGtin(upcA) ? upcA : null;
}

String? normalizeBarcode(String raw, BarcodeFormat format) {
  final digits = raw.replaceAll(RegExp(r'\D'), '');
  if (format == BarcodeFormat.upcE) return _expandUpcE(digits);
  return _validGtin(digits) ? digits : null;
}

List<String> queryTokens(String q) {
  final seen = <String>{};
  final out = <String>[];
  for (final w in _norm(q).split(' ')) {
    if (w.isEmpty || _stopWords.contains(w)) continue;
    if (w.length < 2 && !RegExp(r'\d').hasMatch(w)) continue;
    if (seen.add(w)) out.add(w);
  }
  return out;
}

class _Size {
  final double base; // em kg ou L
  final String label;
  const _Size(this.base, this.label);
}

final RegExp _sizeRe =
    RegExp(r'(?:(\d+)\s*x\s*)?(\d+(?:[.,]\d+)?)\s*(kg|gr|g|ml|litros?|lt|l)\b');

List<_Size> _sizesIn(String text, {bool packs = true}) {
  final out = <_Size>[];
  for (final m in _sizeRe.allMatches(text.toLowerCase())) {
    final q = double.tryParse(m.group(2)!.replaceAll(',', '.'));
    if (q == null || q <= 0) continue;
    final u = m.group(3)!;
    _Size conv(double v) {
      if (u == 'kg') return _Size(v, 'kg');
      if (u == 'g' || u == 'gr') return _Size(v / 1000, 'kg');
      if (u == 'ml') return _Size(v / 1000, 'L');
      return _Size(v, 'L');
    }

    out.add(conv(q));
    if (packs && m.group(1) != null) {
      out.add(conv(q * double.parse(m.group(1)!)));
    }
  }
  return out;
}

class _Query {
  final List<String> tokens;
  final List<_Size> sizes;
  final List<List<String>> joins; // [a, b, ab]
  _Query(this.tokens, this.sizes, this.joins);
  bool get isEmpty => tokens.isEmpty && sizes.isEmpty;
}

_Query parseQuery(String q) {
  final sizes = _sizesIn(q, packs: false);
  final stripped = q.toLowerCase().replaceAll(_sizeRe, ' ');
  final raw = _norm(stripped).split(' ').where((e) => e.isNotEmpty).toList();
  final joins = <List<String>>[
    for (var i = 0; i + 1 < raw.length; i++)
      [raw[i], raw[i + 1], raw[i] + raw[i + 1]]
  ];
  return _Query(queryTokens(stripped), sizes, joins);
}

/// Nota de 0 a 1: quanto o nome do produto bate com o que foi buscado
/// (palavras e tamanho, ex.: 100g não bate com 29g).
double relevance(_Query pq, String name) {
  final total = pq.tokens.length + pq.sizes.length;
  if (total == 0) return 1;
  final n = _norm(name);
  final words = n.split(' ');
  final compact = n.replaceAll(' ', '');
  final joined = <String>{};
  for (final j in pq.joins) {
    if (words.contains(j[2])) {
      joined.add(j[0]);
      joined.add(j[1]);
    }
  }
  var hit = 0.0;
  for (final t in pq.tokens) {
    if (RegExp(r'\d').hasMatch(t)) {
      if (compact.contains(t)) hit += 1;
      continue;
    }
    if (joined.contains(t)) {
      hit += 1;
      continue;
    }
    var best = 0.0;
    for (final w in words) {
      if (w == t) {
        best = 1;
        break;
      }
      if (w.startsWith(t)) {
        final v = t.length / w.length >= 0.5 ? 1.0 : 0.4;
        if (v > best) best = v;
      } else if (w.length >= 5 && t.startsWith(w)) {
        if (best < 0.7) best = 0.7;
      }
    }
    if (best == 0 && t.length >= 5 && compact.contains(t)) best = 1;
    hit += best;
  }
  if (pq.sizes.isNotEmpty) {
    final have = _sizesIn(name);
    for (final qs in pq.sizes) {
      final ok = have.any((h) =>
          h.label == qs.label && (h.base - qs.base).abs() / qs.base <= 0.12);
      if (ok) hit += 1;
    }
  }
  return hit / total;
}

/// Confirma marca/nome e, quando existe, o mesmo peso ou volume.
/// Usado para não comparar embalagens diferentes como se fossem idênticas.
bool isIdenticalProduct(String reference, String candidate) {
  if (reference.trim().isEmpty || _isCode(reference)) return false;
  final pq = parseQuery(reference);
  if (pq.isEmpty || relevance(pq, candidate) < 0.86) return false;
  if (pq.sizes.isEmpty) return true;
  final have = _sizesIn(candidate);
  return pq.sizes.every((wanted) => have.any((found) =>
      found.label == wanted.label &&
      (found.base - wanted.base).abs() / wanted.base <= 0.08));
}

double bestRelevance(String q, List<Item> items) {
  final pq = parseQuery(q);
  if (pq.isEmpty || _isCode(q)) return 1;
  var best = 0.0;
  for (final it in items) {
    final sc = relevance(pq, it.name);
    if (sc > best) best = sc;
  }
  return best;
}

/// "bom bom especialidades nestle" -> "bombom especialidades nestle"
String? joinedVariant(String q) {
  final w = _norm(q).split(' ').where((e) => e.isNotEmpty).toList();
  if (w.length < 2) return null;
  return [w[0] + w[1], ...w.sublist(2)].join(' ');
}

class _Fetched {
  final List<Item> items;
  final String? cep;
  final Phase? forced;
  final String msg;
  _Fetched(this.items, this.cep, this.forced, this.msg);
}

class StoreLogo extends StatelessWidget {
  final Store store;
  final double size;
  const StoreLogo({super.key, required this.store, this.size = 28});

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.25),
      child: Container(
        width: size,
        height: size,
        color: Colors.white,
        padding: EdgeInsets.all(size * 0.1),
        child: Image.network(
          store.logoUrl,
          fit: BoxFit.contain,
          errorBuilder: (_, __, ___) => Container(
            color: store.color,
            alignment: Alignment.center,
            child: Text(store.name.substring(0, 1),
                style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: size * 0.45)),
          ),
        ),
      ),
    );
  }
}

/// Marca do Pechincheiro: sacola de compras com código de barras.
/// É desenhada pelo próprio app, sem depender de imagem externa.
class PechincheiroLogo extends StatelessWidget {
  final double size;
  const PechincheiroLogo({super.key, this.size = 40});

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size.square(size),
        painter: _PechincheiroLogoPainter(),
      );
}

class _PechincheiroLogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final background = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF22A867), Color(0xFF0D5D3C)],
      ).createShader(rect);
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(size.width * .26)),
        background);

    final white = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.width * .075
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final bag = Path()
      ..moveTo(size.width * .25, size.height * .39)
      ..lineTo(size.width * .31, size.height * .78)
      ..lineTo(size.width * .72, size.height * .78)
      ..lineTo(size.width * .78, size.height * .39)
      ..close();
    canvas.drawPath(bag, white);
    canvas.drawArc(
      Rect.fromLTWH(size.width * .36, size.height * .18, size.width * .30,
          size.height * .38),
      3.30,
      2.68,
      false,
      white,
    );

    final bars = Paint()
      ..color = Colors.white
      ..strokeCap = StrokeCap.round;
    for (final x in [.40, .48, .57, .65]) {
      bars.strokeWidth = size.width * (x == .48 ? .045 : .028);
      canvas.drawLine(Offset(size.width * x, size.height * .50),
          Offset(size.width * x, size.height * .67), bars);
    }

    canvas.drawCircle(
        Offset(size.width * .79, size.height * .23),
        size.width * .105,
        Paint()..color = const Color(0xFFFFD54F));
    final coin = TextPainter(
      text: TextSpan(
          text: r'$',
          style: TextStyle(
              color: const Color(0xFF0D5D3C),
              fontSize: size.width * .14,
              fontWeight: FontWeight.w900)),
      textDirection: TextDirection.ltr,
    )..layout();
    coin.paint(canvas,
        Offset(size.width * .79 - coin.width / 2, size.height * .23 - coin.height / 2));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

double? parseMoney(String t) {
  final v = double.tryParse(t.trim().replaceAll(',', '.'));
  return (v == null || v <= 0) ? null : v;
}

String moneyText(double v) => v.toStringAsFixed(2).replaceAll('.', ',');

String signedBrl(double v) =>
    v < -0.004 ? '-${brl(-v)}' : brl(v < 0 ? 0.0 : v);

Color savingColor(double v) =>
    v < -0.004 ? Colors.red.shade700 : Colors.green.shade700;

// ---------------------------------------------------------------------------
// Lista de compras (uma lista por mercado, guardada no celular)
// ---------------------------------------------------------------------------

class ListEntry {
  final String storeId;
  final String name;
  final String url;
  final String? img;
  final double price; // preço unitário no mercado
  final double? shelf; // preço da prateleira informado na hora da pesquisa
  int qty;
  bool checked;

  ListEntry({
    required this.storeId,
    required this.name,
    required this.url,
    required this.price,
    this.img,
    this.shelf,
    this.qty = 1,
    this.checked = false,
  });

  String get key => '$storeId|$url';
  double get total => price * qty;

  /// Economia = (prateleira - preço no mercado) x quantidade.
  double? get saving => shelf == null ? null : (shelf! - price) * qty;

  Map<String, dynamic> toJson() => {
        'storeId': storeId,
        'name': name,
        'url': url,
        'img': img,
        'price': price,
        'shelf': shelf,
        'qty': qty,
        'checked': checked,
      };

  static ListEntry? fromJson(Map j) {
    final price = (j['price'] as num?)?.toDouble();
    final name = j['name']?.toString();
    final storeId = j['storeId']?.toString();
    if (price == null || name == null || storeId == null) return null;
    return ListEntry(
      storeId: storeId,
      name: name,
      url: (j['url'] ?? '').toString(),
      img: j['img']?.toString(),
      price: price,
      shelf: (j['shelf'] as num?)?.toDouble(),
      qty: (j['qty'] as num?)?.toInt() ?? 1,
      checked: j['checked'] == true,
    );
  }
}

class ShoppingList extends ChangeNotifier {
  final List<ListEntry> entries = [];

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString('shopping_list');
      if (raw == null) return;
      final d = jsonDecode(raw);
      if (d is List) {
        for (final j in d) {
          if (j is Map) {
            final e = ListEntry.fromJson(j);
            if (e != null) entries.add(e);
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _save() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(
          'shopping_list', jsonEncode(entries.map((e) => e.toJson()).toList()));
    } catch (_) {}
  }

  void _changed() {
    notifyListeners();
    _save();
  }

  ListEntry? find(String key) {
    for (final e in entries) {
      if (e.key == key) return e;
    }
    return null;
  }

  void upsert(ListEntry e) {
    final i = entries.indexWhere((x) => x.key == e.key);
    if (i >= 0) {
      entries[i] = e;
    } else {
      entries.add(e);
    }
    _changed();
  }

  void setQty(ListEntry e, int q) {
    e.qty = q < 1 ? 1 : q;
    _changed();
  }

  void toggle(ListEntry e) {
    e.checked = !e.checked;
    _changed();
  }

  void remove(ListEntry e) {
    entries.remove(e);
    _changed();
  }

  void clearStore(String storeId) {
    entries.removeWhere((e) => e.storeId == storeId);
    _changed();
  }

  List<ListEntry> of(String storeId) =>
      entries.where((e) => e.storeId == storeId).toList();

  double total([String? storeId]) => entries
      .where((e) => storeId == null || e.storeId == storeId)
      .fold(0.0, (a, e) => a + e.total);

  double saving([String? storeId]) => entries
      .where((e) => storeId == null || e.storeId == storeId)
      .fold(0.0, (a, e) => a + (e.saving ?? 0));
}

final ShoppingList kList = ShoppingList();

class _Cmp {
  final Store store;
  final StoreResult result;
  final Item? item;
  final int others;
  _Cmp(this.store, this.result, this.item, this.others);
}

class ListPage extends StatelessWidget {
  const ListPage({super.key});

  Future<void> _confirmClear(BuildContext context, Store s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Limpar a lista do ${s.name}?'),
        content: const Text('Todos os itens deste mercado serão removidos.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Limpar')),
        ],
      ),
    );
    if (ok == true) kList.clearStore(s.id);
  }

  Widget _entryTile(BuildContext context, ListEntry e) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Checkbox(value: e.checked, onChanged: (_) => kList.toggle(e)),
              Expanded(
                child: InkWell(
                  onTap: () => launchUrl(Uri.parse(e.url),
                      mode: LaunchMode.externalApplication),
                  child: Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(
                      e.name,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        decoration:
                            e.checked ? TextDecoration.lineThrough : null,
                        color: e.checked ? cs.onSurfaceVariant : null,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 48),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${e.qty} × ${brl(e.price)} = ${brl(e.total)}'),
                Row(
                  children: [
                    IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed:
                            e.qty > 1 ? () => kList.setQty(e, e.qty - 1) : null,
                        icon: const Icon(Icons.remove_circle_outline)),
                    Text('${e.qty}',
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700)),
                    IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => kList.setQty(e, e.qty + 1),
                        icon: const Icon(Icons.add_circle_outline)),
                    const Spacer(),
                    IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: 'Remover',
                        onPressed: () => kList.remove(e),
                        icon: const Icon(Icons.delete_outline)),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _storeBlock(BuildContext context, Store s) {
    final items = kList.of(s.id);
    if (items.isEmpty) return const [];
    return [
      Card(
        margin: const EdgeInsets.only(top: 12),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  StoreLogo(store: s, size: 34),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(s.name,
                        style: const TextStyle(
                            fontSize: 18, fontWeight: FontWeight.w700)),
                  ),
                  Text('${items.length} ${items.length == 1 ? 'item' : 'itens'}'),
                ],
              ),
              const SizedBox(height: 6),
              Text('Total neste mercado: ${brl(kList.total(s.id))}'),
              const Divider(height: 20),
              for (final e in items) _entryTile(context, e),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () => _confirmClear(context, s),
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Limpar este mercado'),
                ),
              ),
            ],
          ),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Minha lista'),
        actions: const [
          Padding(
            padding: EdgeInsets.only(right: 16),
            child: Icon(Icons.shopping_bag_outlined),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: kList,
        builder: (context, _) {
          if (kList.entries.isEmpty) {
            final cs = Theme.of(context).colorScheme;
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 92,
                      height: 92,
                      decoration: BoxDecoration(
                          color: cs.primaryContainer, shape: BoxShape.circle),
                      child: Icon(Icons.shopping_bag_outlined,
                          size: 46, color: cs.primary),
                    ),
                    const SizedBox(height: 18),
                    const Text('Sua lista está vazia',
                        style: TextStyle(
                            fontSize: 21, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 7),
                    Text(
                      'Busque um produto e adicione a melhor oferta à sua lista.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            );
          }
          final markets = kStores.where((s) => kList.of(s.id).isNotEmpty).length;
          return ListView(
            padding: const EdgeInsets.all(12),
            children: [
              Card(
                color: Theme.of(context)
                    .colorScheme
                    .primaryContainer
                    .withValues(alpha: .72),
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Resumo do carrinho',
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: _metric(
                                context,
                                'Total estimado',
                                brl(kList.total()),
                                Icons.payments_outlined),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _metric(
                                context,
                                 'Mercados',
                                 '$markets',
                                 Icons.storefront_outlined),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text('${kList.entries.length} produtos adicionados',
                          style: const TextStyle(fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
              ),
              for (final s in kStores) ..._storeBlock(context, s),
            ],
          );
        },
      ),
    );
  }

  Widget _metric(BuildContext context, String label, String value, IconData icon,
      {Color? valueColor}) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest.withValues(alpha: .82),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: cs.primary),
          const SizedBox(height: 7),
          Text(label,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(value,
                style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w900,
                    color: valueColor)),
          ),
        ],
      ),
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await kList.load();
  runApp(const App());
}

class App extends StatelessWidget {
  const App({super.key});

  ThemeData _theme(Brightness brightness) {
    const seed = Color(0xFF18794E);
    final scheme = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: brightness,
      surface: brightness == Brightness.light
          ? const Color(0xFFF7F9F7)
          : const Color(0xFF111512),
    );
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      fontFamily: 'Roboto',
      appBarTheme: AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        titleTextStyle: TextStyle(
          color: scheme.onSurface,
          fontSize: 21,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.4,
        ),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: scheme.surfaceContainerLowest,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: .65)),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerLowest,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: scheme.primary, width: 2),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 48),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
          textStyle: const TextStyle(fontWeight: FontWeight.w700),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        height: 70,
        elevation: 0,
        backgroundColor: scheme.surfaceContainerLowest,
        indicatorColor: scheme.primaryContainer,
        labelTextStyle: WidgetStateProperty.resolveWith((states) => TextStyle(
              fontSize: 12,
              fontWeight: states.contains(WidgetState.selected)
                  ? FontWeight.w800
                  : FontWeight.w600,
            )),
      ),
      chipTheme: ChipThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pechincheiro',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _q = TextEditingController();
  final Map<String, WebScraper> _scrapers = {
    for (final s in kStores) s.id: WebScraper(s)
  };
  final Map<String, StoreResult> _results = {};
  final Set<String> _hidden = {};
  final Set<String> _expanded = {};
  final Set<String> _showAll = {};
  final Map<Item, double> _scores = {};
  double _globalBest = 0;
  String _query = '';
  int _view = 0; // 0 comparar, 1 por mercado, 2 ranking
  String? _scanCode;
  String? _scanName;
  bool _autoScan = false;
  int _token = 0;
  int _navIndex = 0;
  List<String> _recentSearches = [];

  @override
  void initState() {
    super.initState();
    WakelockPlus.enable(); // tela acesa enquanto o app está aberto
    _loadRecentSearches();
  }

  @override
  void dispose() {
    _q.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  Future<void> _loadRecentSearches() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() => _recentSearches = p.getStringList('recent_searches') ?? []);
  }

  Future<void> _rememberSearch(String query) async {
    final clean = query.trim();
    if (clean.isEmpty || _isCode(clean)) return;
    final next = <String>[
      clean,
      ..._recentSearches.where((e) => e.toLowerCase() != clean.toLowerCase()),
    ].take(8).toList();
    if (mounted) setState(() => _recentSearches = next);
    final p = await SharedPreferences.getInstance();
    await p.setStringList('recent_searches', next);
  }

  Future<void> _clearHistory() async {
    final p = await SharedPreferences.getInstance();
    await p.remove('recent_searches');
    if (mounted) setState(() => _recentSearches = []);
  }

  Future<int> _search([String? override]) async {
    final q = (override ?? _q.text).trim();
    if (q.isEmpty) return -1;
    _rememberSearch(q);
    FocusScope.of(context).unfocus();
    final token = ++_token;
    setState(() {
      _navIndex = 1;
      _query = q;
      _expanded.clear();
      _showAll.clear();
      for (final s in kStores) {
        _results[s.id] = const StoreResult(phase: Phase.loading);
      }
      _recompute();
    });
    await Future.wait(kStores.map((s) => _searchStore(s, q, token)));
    var total = 0;
    for (final s in kStores) {
      total += _results[s.id]?.items.length ?? 0;
    }
    return total;
  }

  /// Recalcula a nota de cada item. O corte é global: se algum mercado tem
  /// um item que bate 100%, itens que só batem em parte somem de todos.
  void _recompute() {
    final reference = _scanName ?? _query;
    final pq = parseQuery(reference);
    final noFilter = pq.isEmpty || (_isCode(_query) && _scanName == null);
    _scores.clear();
    var best = 0.0;
    for (final r in _results.values) {
      for (final it in r.items) {
        final sc = noFilter ? 1.0 : relevance(pq, it.name);
        _scores[it] = sc;
        if (sc > best) best = sc;
      }
    }
    _globalBest = best;
  }

  List<Item> _visible(Store s) {
    final r = _results[s.id];
    if (r == null) return const [];
    if (_showAll.contains(s.id)) return r.items;
    final strictScan = _scanName != null;
    final baseThreshold = strictScan ? 0.86 : 0.8;
    final thr = _globalBest < baseThreshold ? _globalBest : baseThreshold;
    final scored = <MapEntry<int, double>>[];
    for (var i = 0; i < r.items.length; i++) {
      final sc = _scores[r.items[i]] ?? 0.0;
      final same = !strictScan || isIdenticalProduct(_scanName!, r.items[i].name);
      if (same && sc >= 0.5 && sc >= thr - 1e-9) {
        scored.add(MapEntry(i, sc));
      }
    }
    scored.sort((a, b) {
      final c = b.value.compareTo(a.value);
      return c != 0 ? c : a.key.compareTo(b.key);
    });
    return [for (final e in scored) r.items[e.key]];
  }

  int _identicalCount(String reference) {
    var count = 0;
    for (final r in _results.values) {
      count += r.items
          .where((it) => !it.unavailable && isIdenticalProduct(reference, it.name))
          .length;
    }
    return count;
  }

  bool _isIdentical(Item it) =>
      _scanName != null && isIdenticalProduct(_scanName!, it.name);

  Future<_Fetched?> _fetch(Store s, String q, int token, StringBuffer dbg) async {
    var items = <Item>[];
    String? cep;
    Phase? forced;
    var msg = '';
    if (s.id == 'goodbom') {
      try {
        items = await fetchGoodBom(s, q);
        dbg.writeln('Requisição direta: ${items.length} itens');
      } catch (e) {
        dbg.writeln('Requisição direta falhou: $e');
      }
    }
    if (items.isEmpty) {
      final r = await _scrapers[s.id]!.search(q);
      if (r == null || token != _token) return null;
      items = r.items;
      cep = r.cep;
      dbg.writeln('WebView: ${r.items.length} itens (${r.withImg} com foto) | '
          'links de produto: ${r.links} | título: ${r.title} | url final: ${r.url}');
      if (r.items.isNotEmpty && r.withImg == 0 && r.sample.isNotEmpty) {
        dbg.writeln('HTML do 1º card (sem foto): ${r.sample}');
      }
      if (r.blocked) {
        forced = Phase.blocked;
        msg = 'Bloqueado pelo site (anti-robô)';
      }
    }
    return _Fetched(items, cep, forced, msg);
  }

  Future<void> _searchStore(Store s, String q, int token) async {
    final sw = Stopwatch()..start();
    final dbg = StringBuffer('Loja: ${s.name}\nBusca: ${s.searchUrl(q)}\n');
    try {
      var f = await _fetch(s, q, token, dbg);
      if (f == null) return;
      var note = '';
      if (f.forced == null && bestRelevance(q, f.items) < 0.8) {
        final v = joinedVariant(q);
        if (v != null && !_isCode(q)) {
          dbg.writeln('Nada parecido. Tentando de novo: ${s.searchUrl(v)}');
          final f2 = await _fetch(s, v, token, dbg);
          if (f2 == null) return;
          if (bestRelevance(q, f2.items) > bestRelevance(q, f.items)) {
            f = f2;
            note = ' · buscou "$v"';
          }
        }
      }
      if (token != _token || !mounted) return;
      sw.stop();
      final _Fetched fin = f;
      dbg.writeln(
          'Melhor semelhança com a busca: ${bestRelevance(q, fin.items).toStringAsFixed(2)} | itens: ${fin.items.length}');
      for (final it in fin.items.take(3)) {
        dbg.writeln('• ${it.name} | ${brl(it.price)} | ${it.raw}');
      }
      setState(() {
        _results[s.id] = StoreResult(
          phase: fin.forced ?? (fin.items.isEmpty ? Phase.empty : Phase.ok),
          items: fin.items,
          message: fin.msg,
          cep: fin.cep,
          ms: sw.elapsedMilliseconds,
          debug: dbg.toString(),
          note: note,
        );
        _recompute();
      });
    } catch (e) {
      if (token != _token || !mounted) return;
      dbg.writeln('ERRO: $e');
      setState(() {
        _results[s.id] = StoreResult(
          phase: Phase.error,
          message: '$e'.replaceFirst('Exception: ', ''),
          ms: sw.elapsedMilliseconds,
          debug: dbg.toString(),
        );
        _recompute();
      });
    }
  }

  Future<void> _scan() async {
    var st = await Permission.camera.status;
    if (!st.isGranted) st = await Permission.camera.request();
    if (!st.isGranted) {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Permissão da câmera'),
          content: Text(
              'O app precisa da câmera para ler o código de barras (situação atual: ${st.name}). '
              'Toque em "Abrir configurações", entre em Permissões > Câmera e escolha "Permitir".'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancelar')),
            FilledButton(
                onPressed: () {
                  openAppSettings();
                  Navigator.pop(ctx);
                },
                child: const Text('Abrir configurações')),
          ],
        ),
      );
      return;
    }
    if (!mounted) return;
    final code = await Navigator.of(context)
        .push<String>(MaterialPageRoute(builder: (_) => const ScanPage()));
    if (code == null || !mounted) return;
    setState(() {
      _scanCode = code;
      _scanName = null;
      _view = 0;
    });
    _q.text = code;
    final nameFuture = lookupEanName(code);
    // Começa a pesquisa pelo código imediatamente. Se a identificação pelo
    // catálogo chegar em até 3 s, troca sem esperar e pesquisa pelo nome exato.
    final codeSearch = _search(code);
    final name = await nameFuture.timeout(
      const Duration(seconds: 3),
      onTimeout: () => null,
    );
    if (!mounted) return;
    if (name != null) {
      setState(() {
        _scanName = name;
        _recompute();
      });
      _q.text = name;
      final namedTotal = await _search(name);
      if (!mounted) return;
      if (namedTotal == 0 || _identicalCount(name) == 0) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Produto não encontrado nos quatro supermercados.')));
      }
      return;
    }
    final total = await codeSearch;
    if (!mounted) return;
    if (total == 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text(
              'Produto não identificado. Faça uma nova leitura ou pesquise pelo nome.')));
    }
  }

  Future<void> _open(String url) async {
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (_) {}
  }

  Future<void> _openSettings() async {
    await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const SettingsPage()));
  }

  void _openDiag() {
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => DiagPage(results: Map.of(_results))));
  }

  // ----------------------------- UI --------------------------------------

  void _submit() {
    setState(() {
      _scanCode = null;
      _scanName = null;
    });
    _search();
  }

  void _openList() {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const ListPage()));
  }

  void _openHistory() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => HistoryPage(
        searches: _recentSearches,
        onClear: _clearHistory,
        onSearch: (term) {
          Navigator.of(context).pop();
          _q.text = term;
          _search(term);
        },
      ),
    ));
  }

  String? _guessName() {
    for (final s in kStores) {
      final v = _visible(s).where((i) => !i.unavailable);
      if (v.isNotEmpty) return v.first.name;
    }
    return null;
  }

  /// Janela de quantidade: confirma e adiciona o produto na lista do mercado.
  Future<void> _addToList(Item it) async {
    final existing = kList.find('${it.store.id}|${it.url}');
    var qty = existing?.qty ?? 1;
    var auto = _autoScan;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          return AlertDialog(
            title: Text(existing == null
                ? 'Adicionar à lista — ${it.store.name}'
                : 'Já está na lista — atualizar'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(it.name,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text('${brl(it.price)} no ${it.store.name}'),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      const Text('Quantidade'),
                      const Spacer(),
                      IconButton(
                          onPressed: qty > 1 ? () => setD(() => qty--) : null,
                          icon: const Icon(Icons.remove_circle_outline)),
                      Text('$qty',
                          style: const TextStyle(
                              fontSize: 20, fontWeight: FontWeight.w700)),
                      IconButton(
                          onPressed: () => setD(() => qty++),
                          icon: const Icon(Icons.add_circle_outline)),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text('Total: ${brl(it.price * qty)}',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: auto,
                    onChanged: (v) => setD(() => auto = v ?? false),
                    title: const Text('Escanear o próximo depois de adicionar',
                        style: TextStyle(fontSize: 13)),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Cancelar')),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(existing == null ? 'Adicionar' : 'Atualizar')),
            ],
          );
        },
      ),
    );
    if (ok != true) return;
    kList.upsert(ListEntry(
      storeId: it.store.id,
      name: it.name,
      url: it.url,
      img: it.img,
      price: it.price,
      shelf: existing?.shelf,
      qty: qty,
      checked: existing?.checked ?? false,
    ));
    HapticFeedback.mediumImpact();
    _autoScan = auto;
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(
          '${existing == null ? 'Adicionado à' : 'Atualizada a'} lista do ${it.store.name}'),
      action: SnackBarAction(label: 'Ver lista', onPressed: _openList),
    ));
    if (auto) await _scan();
  }

  // ----------------------------- UI --------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const PechincheiroLogo(size: 36),
            const SizedBox(width: 10),
            const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Pechincheiro'),
                Text('Achou, comparou, economizou',
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.w500)),
              ],
            ),
          ],
        ),
        actions: [
          ListenableBuilder(
            listenable: kList,
            builder: (context, _) => IconButton(
              tooltip: 'Lista de compras',
              icon: Badge(
                isLabelVisible: kList.entries.isNotEmpty,
                label: Text('${kList.entries.length}'),
                child: const Icon(Icons.shopping_cart_outlined),
              ),
              onPressed: _openList,
            ),
          ),
          PopupMenuButton<String>(
            tooltip: 'Mais opções',
            onSelected: (value) {
              if (value == 'stores') _openSettings();
              if (value == 'diag') _openDiag();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'stores',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.storefront_outlined),
                  title: Text('Abrir mercados'),
                ),
              ),
              PopupMenuItem(
                value: 'diag',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.bug_report_outlined),
                  title: Text('Diagnóstico'),
                ),
              ),
            ],
          ),
        ],
      ),
      body: Stack(
        children: [
          // WebViews invisíveis (ficam atrás da tela principal).
          for (final s in kStores)
            Positioned.fill(
                child: WebViewWidget(controller: _scrapers[s.id]!.controller)),
          Positioned.fill(
            child: Container(
              color: Theme.of(context).scaffoldBackgroundColor,
              child: _navIndex == 0
                  ? _homeContent()
                  : Column(
                      children: [
                        _searchBar(compact: true),
                        Expanded(child: _content()),
                      ],
                    ),
            ),
          ),
        ],
      ),
      floatingActionButton: _results.isEmpty
          ? null
          : FloatingActionButton.extended(
              onPressed: _scan,
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Nova leitura'),
            ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _navIndex,
        onDestinationSelected: (index) {
          if (index == 2) {
            _openList();
          } else if (index == 3) {
            _openHistory();
          } else {
            setState(() => _navIndex = index);
          }
        },
        destinations: [
          const NavigationDestination(
              icon: Icon(Icons.home_outlined),
              selectedIcon: Icon(Icons.home),
              label: 'Início'),
          const NavigationDestination(
              icon: Icon(Icons.search_outlined),
              selectedIcon: Icon(Icons.search),
              label: 'Buscar'),
          NavigationDestination(
            icon: ListenableBuilder(
              listenable: kList,
              builder: (_, __) => Badge(
                isLabelVisible: kList.entries.isNotEmpty,
                label: Text('${kList.entries.length}'),
                child: const Icon(Icons.shopping_bag_outlined),
              ),
            ),
            selectedIcon: const Icon(Icons.shopping_bag),
            label: 'Minha lista',
          ),
          const NavigationDestination(
              icon: Icon(Icons.history), label: 'Histórico'),
        ],
      ),
    );
  }

  Widget _homeContent() {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(20, 22, 20, 20),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [cs.primary, const Color(0xFF0D5D3C)],
            ),
            borderRadius: BorderRadius.circular(26),
            boxShadow: [
              BoxShadow(
                color: cs.primary.withValues(alpha: .22),
                blurRadius: 22,
                offset: const Offset(0, 10),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  PechincheiroLogo(size: 52),
                  SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Pechincheiro',
                            style: TextStyle(
                                color: Colors.white,
                                fontSize: 22,
                                fontWeight: FontWeight.w900)),
                        Text('Seu comparador no supermercado',
                            style: TextStyle(color: Colors.white70, fontSize: 12)),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              const Text('Compare antes de comprar',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 23,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -.4)),
              const SizedBox(height: 5),
              Text('Encontre o menor preço em 4 supermercados.',
                  style: TextStyle(color: Colors.white.withValues(alpha: .82))),
              const SizedBox(height: 18),
              _searchBar(inHero: true),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: cs.primary,
                    minimumSize: const Size.fromHeight(54),
                  ),
                  onPressed: _scan,
                  icon: const Icon(Icons.qr_code_scanner, size: 25),
                  label: const Text('Escanear produto'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        Row(
          children: [
            const Expanded(
              child: Text('Supermercados',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            ),
            TextButton(onPressed: _openSettings, child: const Text('Abrir sites')),
          ],
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 92,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: kStores.length,
            separatorBuilder: (_, __) => const SizedBox(width: 10),
            itemBuilder: (_, i) {
              final s = kStores[i];
              return InkWell(
                borderRadius: BorderRadius.circular(18),
                onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => SitePage(store: s))),
                child: Container(
                  width: 112,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerLowest,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: cs.outlineVariant),
                  ),
                  child: Column(
                    children: [
                      StoreLogo(store: s, size: 38),
                      const SizedBox(height: 8),
                      Text(s.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w700)),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        if (_recentSearches.isNotEmpty) ...[
          const SizedBox(height: 24),
          Row(
            children: [
              const Expanded(
                child: Text('Buscas recentes',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
              ),
              TextButton(onPressed: _openHistory, child: const Text('Ver todas')),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final term in _recentSearches.take(5))
                ActionChip(
                  avatar: const Icon(Icons.history, size: 18),
                  label: Text(term),
                  onPressed: () {
                    _q.text = term;
                    _search(term);
                  },
                ),
            ],
          ),
        ],
        const SizedBox(height: 24),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Icon(Icons.lightbulb_outline, color: cs.primary),
                ),
                const SizedBox(width: 14),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Dica para comparar melhor',
                          style: TextStyle(fontWeight: FontWeight.w800)),
                      SizedBox(height: 3),
                      Text('Confira marca, peso e quantidade antes de escolher.',
                          style: TextStyle(fontSize: 13)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _searchBar({bool compact = false, bool inHero = false}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: inHero
          ? EdgeInsets.zero
          : EdgeInsets.fromLTRB(
              compact ? 12.0 : 8.0, 8, compact ? 12.0 : 8.0, 0),
      child: Row(
        children: [
          if (!inHero) ...[
            IconButton.filled(
                tooltip: 'Escanear código de barras',
                iconSize: 27,
                onPressed: _scan,
                icon: const Icon(Icons.qr_code_scanner)),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: TextField(
              controller: _q,
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
              style: inHero ? const TextStyle(color: Colors.black87) : null,
              cursorColor: inHero ? const Color(0xFF18794E) : null,
              decoration: InputDecoration(
                hintText: 'O que você quer comparar?',
                prefixIcon: inHero ? Icon(Icons.search, color: cs.primary) : null,
                fillColor: inHero ? Colors.white : null,
                hintStyle: TextStyle(color: Colors.grey.shade600),
                suffixIcon: _q.text.isNotEmpty
                    ? IconButton(
                        tooltip: 'Limpar',
                        icon: const Icon(Icons.clear),
                        onPressed: () => setState(() => _q.clear()))
                    : null,
              ),
            ),
          ),
          const SizedBox(width: 8),
          IconButton.filled(
            tooltip: 'Buscar',
            iconSize: 26,
            onPressed: _submit,
            style: inHero
                ? IconButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: cs.primary,
                    minimumSize: const Size(54, 54),
                  )
                : null,
            icon: const Icon(Icons.arrow_forward),
          ),
        ],
      ),
    );
  }

  Widget _productHeader() {
    final cs = Theme.of(context).colorScheme;
    final scanning = _scanCode != null;
    final title =
        scanning ? (_scanName ?? _guessName() ?? 'Código $_scanCode') : _query;
    final sub = scanning
        ? 'Código lido: $_scanCode${_scanName == null ? ' · nome estimado pelos resultados' : ''}'
        : 'Resultados para a sua busca';
    return Card(
      color: cs.primaryContainer.withValues(alpha: .72),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.primary,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(scanning ? Icons.qr_code_2 : Icons.search,
                  color: cs.onPrimary, size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(sub, style: const TextStyle(fontSize: 12)),
                  const SizedBox(height: 2),
                  Text(title,
                      style: const TextStyle(
                          fontSize: 18, fontWeight: FontWeight.w800)),
                  if (scanning && _scanName != null && _scanName != _query)
                    TextButton.icon(
                      style: TextButton.styleFrom(
                          padding: EdgeInsets.zero,
                          visualDensity: VisualDensity.compact),
                      onPressed: () {
                        _q.text = _scanName!;
                        _search(_scanName);
                      },
                      icon: const Icon(Icons.search, size: 18),
                      label: const Text('Buscar pelo nome'),
                    ),
                ],
              ),
            ),
            IconButton.filledTonal(
              tooltip: 'Ler outro produto',
              onPressed: _scan,
              icon: const Icon(Icons.qr_code_scanner),
            ),
          ],
        ),
      ),
    );
  }

  Widget _emptySearchState() {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        const SizedBox(height: 24),
        Center(
          child: Container(
            width: 92,
            height: 92,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.manage_search, size: 48, color: cs.primary),
          ),
        ),
        const SizedBox(height: 20),
        const Text('Busque um produto',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
        const SizedBox(height: 8),
        Text(
          'Digite o nome ou escaneie o código de barras para comparar os preços.',
          textAlign: TextAlign.center,
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 22),
        FilledButton.icon(
          onPressed: _scan,
          icon: const Icon(Icons.qr_code_scanner),
          label: const Text('Usar o scanner'),
        ),
      ],
    );
  }

  Widget _content() {
    if (_results.isEmpty) {
      return _emptySearchState();
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
      children: [
        _productHeader(),
        SegmentedButton<int>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: 0, label: Text('Comparar')),
            ButtonSegment(value: 1, label: Text('Por mercado')),
            ButtonSegment(value: 2, label: Text('Ranking')),
          ],
          selected: {_view},
          onSelectionChanged: (v) => setState(() => _view = v.first),
        ),
        const SizedBox(height: 4),
        _statusChips(),
        if (_view != 0) _summary(),
        if (_view == 2)
          ..._rankingList()
        else if (_view == 1)
          ..._storeSections()
        else
          ..._compareRows(),
      ],
    );
  }

  Widget _badge(String t, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration:
            BoxDecoration(color: c, borderRadius: BorderRadius.circular(8)),
        child: Text(t,
            style: const TextStyle(
                color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700)),
      );

  /// Modo "Comparar": uma linha por mercado com o melhor resultado de cada um.
  List<Widget> _compareRows() {
    final cmps = <_Cmp>[];
    for (final s in kStores) {
      if (_hidden.contains(s.id)) continue;
      final r = _results[s.id];
      if (r == null) continue;
      Item? best;
      var others = 0;
      if (r.phase == Phase.ok) {
        final vis = _visible(s);
        final avail = vis.where((i) => !i.unavailable).toList();
        if (avail.isNotEmpty) {
          best = avail.first;
          others = vis.length - 1;
        } else if (vis.isNotEmpty) {
          best = vis.first;
          others = vis.length - 1;
        }
      }
      cmps.add(_Cmp(s, r, best, others));
    }
    int group(_Cmp c) {
      final it = c.item;
      if (it == null) return 2;
      return it.unavailable ? 1 : 0;
    }

    cmps.sort((a, b) {
      final ga = group(a);
      final gb = group(b);
      if (ga != gb) return ga.compareTo(gb);
      if (ga == 0) return a.item!.price.compareTo(b.item!.price);
      return 0;
    });

    final avail = cmps.where((c) => group(c) == 0).toList();
    double? minPrice;
    double? minUnit;
    String? unitLabel;
    if (avail.length >= 2) {
      minPrice = avail.map((c) => c.item!.price).reduce((a, b) => a < b ? a : b);
      for (final c in avail) {
        final u = c.item!.unit;
        if (u != null) {
          unitLabel = u.label;
          break;
        }
      }
      if (unitLabel != null) {
        final us = avail
            .where((c) => c.item!.unit?.label == unitLabel)
            .map((c) => c.item!.unit!.value)
            .toList();
        if (us.length >= 2) minUnit = us.reduce((a, b) => a < b ? a : b);
      }
    }

    final out = <Widget>[];
    for (final c in cmps) {
      final it = c.item;
      if (it == null) {
        out.add(_statusCard(c));
        continue;
      }
      final isAvail = group(c) == 0;
      final cheapPrice =
          isAvail && minPrice != null && (it.price - minPrice).abs() < 0.005;
      final cheapUnit = isAvail &&
          minUnit != null &&
          it.unit != null &&
          it.unit!.label == unitLabel &&
          (it.unit!.value - minUnit).abs() < 0.005;
      out.add(_cmpCard(c, it, cheapPrice, cheapUnit,
          minPrice == null ? null : it.price - minPrice));
    }
    return out;
  }

  Widget _statusCard(_Cmp c) {
    final cs = Theme.of(context).colorScheme;
    final r = c.result;
    String text;
    switch (r.phase) {
      case Phase.loading:
        text = 'buscando...';
        break;
      case Phase.empty:
        text = 'produto não encontrado';
        break;
      case Phase.blocked:
        text = r.message;
        break;
      case Phase.error:
        text = 'indisponível: ${r.message}';
        break;
      case Phase.ok:
        text = r.items.isEmpty
            ? 'produto não encontrado'
            : 'produto idêntico não encontrado';
        break;
      default:
        text = '';
    }
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 5),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              children: [
                StoreLogo(store: c.store, size: 28),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(c.store.name,
                          style: const TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w700)),
                      Text(text,
                          style: TextStyle(
                              fontSize: 12, color: cs.onSurfaceVariant)),
                    ],
                  ),
                ),
                if (r.phase == Phase.loading)
                  const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
            if (r.phase == Phase.ok && r.items.isNotEmpty)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => setState(() => _showAll.add(c.store.id)),
                  child: Text('Mostrar os ${r.items.length} resultados mesmo assim'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _cmpCard(
      _Cmp c, Item it, bool cheapPrice, bool cheapUnit, double? priceGap) {
    final cs = Theme.of(context).colorScheme;
    final highlight = cheapPrice || cheapUnit;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
            color: highlight ? Colors.green.shade600 : Colors.transparent,
            width: 2),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _addToList(it),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  StoreLogo(store: c.store, size: 34),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(c.store.name,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700)),
                  ),
                ],
              ),
              if (_scanName != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _badge(
                    _isIdentical(it)
                        ? 'Produto idêntico confirmado'
                        : 'Produto semelhante — confira a embalagem',
                    _isIdentical(it) ? Colors.green.shade700 : Colors.orange.shade800,
                  ),
                ),
              if (highlight)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Wrap(
                    spacing: 6,
                    children: [
                       if (cheapPrice) _badge('Melhor preço', Colors.green.shade700),
                      if (cheapUnit)
                        _badge('Menor R\$/${it.unit!.label}',
                            Colors.teal.shade700),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 78,
                    height: 78,
                    margin: const EdgeInsets.only(right: 12),
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: cs.outlineVariant),
                    ),
                    child: it.img != null && it.img!.startsWith('http')
                        ? Image.network(
                            it.img!,
                            fit: BoxFit.contain,
                            errorBuilder: (_, __, ___) => Icon(
                                Icons.inventory_2_outlined,
                                color: cs.outline),
                          )
                        : Icon(Icons.inventory_2_outlined, color: cs.outline),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(it.name,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 14)),
                        if (it.unavailable)
                          Text('Indisponível',
                              style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.red.shade700)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(brl(it.price),
                          style: const TextStyle(
                              fontSize: 26, fontWeight: FontWeight.w800)),
                      if (it.oldPrice != null && it.oldPrice! > it.price)
                        Text(brl(it.oldPrice!),
                            style: TextStyle(
                                fontSize: 12,
                                decoration: TextDecoration.lineThrough,
                                color: cs.onSurfaceVariant)),
                      if (it.unit != null)
                        Text('${brl(it.unit!.value)}/${it.unit!.label}',
                            style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: cs.primary)),
                      if (priceGap != null && priceGap > .005)
                        Text('+${brl(priceGap)}',
                            style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: cs.onSurfaceVariant)),
                    ],
                  ),
                ],
              ),
              if (it.extra.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(top: 10),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer.withValues(alpha: .55),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Preços por quantidade',
                          style: TextStyle(
                              fontSize: 11, fontWeight: FontWeight.w800)),
                      for (final e in it.extra)
                        Text(e,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 12, color: cs.onSurfaceVariant)),
                    ],
                  ),
                ),
              Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  spacing: 4,
                  children: [
                    if (c.others > 0)
                      TextButton(
                          onPressed: () => setState(() => _view = 1),
                          child: Text('+${c.others} parecidos')),
                    TextButton.icon(
                        onPressed: () => _open(it.url),
                        icon: const Icon(Icons.open_in_new, size: 18),
                        label: const Text('Site')),
                    FilledButton.tonalIcon(
                        onPressed: () => _addToList(it),
                        icon: const Icon(Icons.add_shopping_cart, size: 18),
                        label: const Text('Lista')),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _statusChips() {
    return Wrap(
      spacing: 8,
      runSpacing: 0,
      children: [
        for (final s in kStores) _chip(s),
      ],
    );
  }

  Widget _chip(Store s) {
    final r = _results[s.id];
    Widget avatar;
    switch (r?.phase ?? Phase.idle) {
      case Phase.loading:
        avatar = const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2));
        break;
      case Phase.ok:
        avatar = _visible(s).isEmpty
            ? const Icon(Icons.remove_circle_outline, size: 16)
            : const Icon(Icons.check_circle, size: 16, color: Colors.green);
        break;
      case Phase.empty:
        avatar = const Icon(Icons.remove_circle_outline, size: 16);
        break;
      default:
        avatar = const Icon(Icons.error_outline, size: 16, color: Colors.red);
    }
    return FilterChip(
      avatar: StoreLogo(store: s, size: 20),
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(s.name),
          const SizedBox(width: 6),
          SizedBox(width: 16, height: 16, child: Center(child: avatar)),
        ],
      ),
      selected: !_hidden.contains(s.id),
      onSelected: (v) => setState(() {
        if (v) {
          _hidden.remove(s.id);
        } else {
          _hidden.add(s.id);
        }
      }),
    );
  }

  Widget _summary() {
    final cands = <Item>[];
    var pending = false;
    for (final s in kStores) {
      if (_hidden.contains(s.id)) continue;
      final r = _results[s.id];
      if (r == null) continue;
      if (r.phase == Phase.loading) pending = true;
      cands.addAll(_visible(s).where((i) => !i.unavailable).take(5));
    }
    if (cands.isEmpty) return const SizedBox.shrink();

    final byPrice = [...cands]..sort((a, b) => a.price.compareTo(b.price));
    final best = byPrice.first;
    final bestName =
        best.name.length > 42 ? '${best.name.substring(0, 42)}…' : best.name;
    final lines = <String>[
      'Menor preço: ${brl(best.price)} no ${best.store.name}',
      bestName,
    ];
    for (final label in ['kg', 'L']) {
      final withUnit =
          cands.where((i) => i.unit != null && i.unit!.label == label).toList();
      if (withUnit.length >= 2) {
        withUnit.sort((a, b) => a.unit!.value.compareTo(b.unit!.value));
        final b = withUnit.first;
        lines.add(
            'Menor por $label: ${brl(b.unit!.value)}/$label no ${b.store.name}');
      }
    }
    if (pending) lines.add('Ainda buscando em alguns mercados...');

    return Card(
      color: Theme.of(context).colorScheme.primaryContainer,
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < lines.length; i++)
              Text(lines[i],
                  style: TextStyle(
                      fontSize: i == 0 ? 16 : 13,
                      fontWeight: i == 0 ? FontWeight.w700 : FontWeight.w500,
                      fontStyle: i == 1 ? FontStyle.italic : FontStyle.normal)),
            const SizedBox(height: 2),
            const Text(
              'Considera só os resultados parecidos com a busca (até 5 por mercado).',
              style: TextStyle(fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _storeSections() {
    final out = <Widget>[];
    for (final s in kStores) {
      if (_hidden.contains(s.id)) continue;
      final r = _results[s.id];
      if (r == null) continue;
      out.add(_sectionHeader(s, r));
      if (r.phase == Phase.loading) {
        out.add(const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: LinearProgressIndicator()));
        continue;
      }
      final vis = _visible(s);
      final hiddenCount = r.items.length - vis.length;
      final showingAll = _showAll.contains(s.id);
      if (vis.isEmpty && r.items.isNotEmpty) {
        out.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text('Produto idêntico não encontrado no ${s.name}.'),
        ));
        out.add(TextButton(
          onPressed: () => setState(() => _showAll.add(s.id)),
          child: Text('Mostrar os ${r.items.length} resultados sem relação'),
        ));
        continue;
      }
      final expanded = _expanded.contains(s.id);
      final shown = expanded ? vis : vis.take(5).toList();
      for (final it in shown) {
        out.add(_tile(it, showStore: false));
      }
      if (vis.length > 5) {
        out.add(TextButton(
          onPressed: () => setState(() {
            if (expanded) {
              _expanded.remove(s.id);
            } else {
              _expanded.add(s.id);
            }
          }),
          child: Text(expanded ? 'Mostrar menos' : 'Ver mais (${vis.length - 5})'),
        ));
      }
      if (!showingAll && hiddenCount > 0) {
        out.add(TextButton(
          onPressed: () => setState(() => _showAll.add(s.id)),
          child: Text('Mostrar também $hiddenCount sem relação'),
        ));
      } else if (showingAll) {
        out.add(TextButton(
          onPressed: () => setState(() => _showAll.remove(s.id)),
          child: const Text('Ocultar resultados sem relação'),
        ));
      }
    }
    return out;
  }

  Widget _sectionHeader(Store s, StoreResult r) {
    final cs = Theme.of(context).colorScheme;
    String status;
    switch (r.phase) {
      case Phase.loading:
        status = 'buscando...';
        break;
      case Phase.ok:
        status =
            '${_visible(s).length} de ${r.items.length} parecidos · ${(r.ms / 1000).toStringAsFixed(1)}s${r.note}';
        break;
      case Phase.empty:
        status = 'produto não encontrado';
        break;
      case Phase.blocked:
        status = r.message;
        break;
      case Phase.error:
        status = 'indisponível: ${r.message}';
        break;
      default:
        status = '';
    }
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StoreLogo(store: s, size: 30),
              const SizedBox(width: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                    color: s.color, borderRadius: BorderRadius.circular(8)),
                child: Text(s.name,
                    style: const TextStyle(
                        color: Colors.white, fontWeight: FontWeight.w700)),
              ),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(status,
                      style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12))),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _rankingList() {
    final all = <Item>[];
    for (final s in kStores) {
      if (_hidden.contains(s.id)) continue;
      final r = _results[s.id];
      if (r == null) continue;
      all.addAll(_visible(s).where((i) => !i.unavailable).take(12));
    }
    if (all.isEmpty) {
      return [
        const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: Text('Sem resultados ainda.')))
      ];
    }
    all.sort((a, b) {
      final ua = a.unit?.value;
      final ub = b.unit?.value;
      if (ua != null && ub != null) return ua.compareTo(ub);
      if (ua != null) return -1;
      if (ub != null) return 1;
      return a.price.compareTo(b.price);
    });
    return [
      const Padding(
        padding: EdgeInsets.only(bottom: 4),
        child: Text('Ordenado pelo menor preço por kg/L (itens sem peso no final).',
            style: TextStyle(fontSize: 12)),
      ),
      for (final it in all.take(40)) _tile(it, showStore: true),
    ];
  }

  Widget _tile(Item it, {required bool showStore}) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _addToList(it),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (it.img != null && it.img!.startsWith('http'))
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Image.network(
                    it.img!,
                    width: 56,
                    height: 56,
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) =>
                        const SizedBox(width: 56, height: 56),
                  ),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (showStore)
                      Container(
                        margin: const EdgeInsets.only(bottom: 4),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 2),
                        decoration: BoxDecoration(
                            color: it.store.color,
                            borderRadius: BorderRadius.circular(6)),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            StoreLogo(store: it.store, size: 16),
                            const SizedBox(width: 4),
                            Text(it.store.name,
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600)),
                          ],
                        ),
                      ),
                    if (_scanName != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          _isIdentical(it)
                              ? '✓ Produto idêntico'
                              : 'Produto semelhante — confira a embalagem',
                          style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: _isIdentical(it)
                                  ? Colors.green.shade700
                                  : Colors.orange.shade800),
                        ),
                      ),
                    Text(it.name,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 14)),
                    for (final e in it.extra)
                      Text(e,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12, color: cs.onSurfaceVariant)),
                    if (it.unavailable)
                      Text('Indisponível',
                          style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: Colors.red.shade700)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(brl(it.price),
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.w800)),
                  if (it.oldPrice != null && it.oldPrice! > it.price)
                    Text(brl(it.oldPrice!),
                        style: TextStyle(
                            fontSize: 12,
                            decoration: TextDecoration.lineThrough,
                            color: cs.onSurfaceVariant)),
                  if (it.unit != null)
                    Text('${brl(it.unit!.value)}/${it.unit!.label}',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: cs.primary)),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: 'Abrir no site',
                          iconSize: 20,
                          onPressed: () => _open(it.url),
                          icon: const Icon(Icons.open_in_new)),
                      IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: 'Adicionar à lista',
                          iconSize: 22,
                          onPressed: () => _addToList(it),
                          icon: const Icon(Icons.add_shopping_cart)),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Histórico de buscas
// ---------------------------------------------------------------------------

class HistoryPage extends StatelessWidget {
  final List<String> searches;
  final Future<void> Function() onClear;
  final ValueChanged<String> onSearch;

  const HistoryPage({
    super.key,
    required this.searches,
    required this.onClear,
    required this.onSearch,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Histórico'),
        actions: [
          if (searches.isNotEmpty)
            TextButton(
              onPressed: () async {
                await onClear();
                if (context.mounted) Navigator.of(context).pop();
              },
              child: const Text('Limpar'),
            ),
        ],
      ),
      body: searches.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 88,
                      height: 88,
                      decoration: BoxDecoration(
                          color: cs.primaryContainer, shape: BoxShape.circle),
                      child: Icon(Icons.history, size: 44, color: cs.primary),
                    ),
                    const SizedBox(height: 18),
                    const Text('Nenhuma busca recente',
                        style: TextStyle(
                            fontSize: 20, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 6),
                    Text('Seus últimos produtos pesquisados aparecerão aqui.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: cs.onSurfaceVariant)),
                  ],
                ),
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.all(16),
              itemCount: searches.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (_, i) {
                final term = searches[i];
                return Card(
                  child: ListTile(
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                    leading: Container(
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        color: cs.secondaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(Icons.history, size: 20),
                    ),
                    title: Text(term,
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                    subtitle: const Text('Toque para buscar novamente'),
                    trailing: const Icon(Icons.north_west, size: 20),
                    onTap: () => onSearch(term),
                  ),
                );
              },
            ),
    );
  }
}

// ---------------------------------------------------------------------------
// Scanner
// ---------------------------------------------------------------------------

class ScanPage extends StatefulWidget {
  const ScanPage({super.key});

  @override
  State<ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<ScanPage> {
  final MobileScannerController _c = MobileScannerController(
    formats: const [
      BarcodeFormat.ean13,
      BarcodeFormat.ean8,
      BarcodeFormat.upcA,
      BarcodeFormat.upcE,
      BarcodeFormat.itf,
    ],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );
  bool _done = false;
  bool _torchOn = false;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Escanear produto'),
        titleTextStyle: const TextStyle(
            color: Colors.white, fontSize: 20, fontWeight: FontWeight.w800),
        actions: [
          IconButton(
            tooltip: 'Lanterna',
            icon: Icon(_torchOn
                ? Icons.flashlight_on
                : Icons.flashlight_on_outlined),
            onPressed: () {
              _c.toggleTorch();
              setState(() => _torchOn = !_torchOn);
            },
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _c,
            scanWindow: Rect.fromCenter(
              center: Offset(screen.width / 2, screen.height * .38),
              width: screen.width - 48,
              height: 190,
            ),
            errorBuilder: (context, error, child) {
              final msg = error.errorDetails?.message ?? '';
              return ColoredBox(
                color: Theme.of(context).scaffoldBackgroundColor,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.no_photography_outlined, size: 52),
                        const SizedBox(height: 12),
                        const Text('Não foi possível abrir a câmera',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w800)),
                        const SizedBox(height: 8),
                        SelectableText('Motivo: ${error.errorCode.name} $msg',
                            textAlign: TextAlign.center),
                        const SizedBox(height: 18),
                        FilledButton.icon(
                            onPressed: () => openAppSettings(),
                            icon: const Icon(Icons.settings_outlined),
                            label: const Text('Abrir configurações do app')),
                        TextButton(
                            onPressed: () => _c.start(),
                            child: const Text('Tentar de novo')),
                      ],
                    ),
                  ),
                ),
              );
            },
            onDetect: (capture) {
              if (_done) return;
              for (final b in capture.barcodes) {
                final raw = b.rawValue;
                if (raw == null || raw.isEmpty) continue;
                final v = normalizeBarcode(raw, b.format);
                if (v == null) continue;
                _done = true;
                HapticFeedback.vibrate();
                Future<void>.delayed(const Duration(milliseconds: 90),
                    HapticFeedback.mediumImpact);
                setState(() {});
                Future<void>.delayed(const Duration(milliseconds: 220), () {
                  if (mounted) Navigator.of(context).pop(v);
                });
                break;
              }
            },
          ),
          IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.black.withValues(alpha: .52),
                    Colors.transparent,
                    Colors.transparent,
                    Colors.black.withValues(alpha: .74),
                  ],
                  stops: const [0, .28, .58, 1],
                ),
              ),
            ),
          ),
          Align(
            alignment: const Alignment(0, -.18),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              width: 292,
              height: 170,
              decoration: BoxDecoration(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(
                    color: _done ? const Color(0xFF6EE7A8) : Colors.white,
                    width: 3),
                boxShadow: const [
                  BoxShadow(color: Colors.black38, blurRadius: 18),
                ],
              ),
              child: Center(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 160),
                  child: _done
                      ? const Icon(Icons.check_circle,
                          key: ValueKey('ok'),
                          color: Color(0xFF6EE7A8),
                          size: 58)
                      : Container(
                          key: const ValueKey('line'),
                          height: 2,
                          margin: const EdgeInsets.symmetric(horizontal: 24),
                          color: const Color(0xFF6EE7A8),
                        ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 24,
            right: 24,
            bottom: 32,
            child: SafeArea(
              top: false,
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: .72),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: Colors.white24),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(_done ? Icons.check_circle : Icons.qr_code_scanner,
                        color: _done
                            ? const Color(0xFF6EE7A8)
                            : Colors.white),
                    const SizedBox(height: 8),
                    Text(
                      _done
                          ? 'Código identificado!'
                          : 'Posicione o código dentro da moldura',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w800),
                    ),
                    if (!_done) ...[
                      const SizedBox(height: 4),
                      const Text('Leitura rápida com validação automática do código.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white70, fontSize: 12)),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Acesso direto aos mercados
// ---------------------------------------------------------------------------

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Abrir mercados')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: .65),
              borderRadius: BorderRadius.circular(20),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.location_on_outlined),
                SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Abra cada mercado e digite o CEP diretamente no site. A escolha de loja fica salva pelo próprio supermercado.',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          for (final s in kStores)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Card(
                child: ListTile(
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  leading: StoreLogo(store: s, size: 44),
                  title: Text(s.name,
                      style: const TextStyle(fontWeight: FontWeight.w800)),
                  subtitle: Text(s.id == 'goodbom'
                      ? 'Loja de Mogi Mirim já selecionada'
                      : 'Abra e informe seu CEP no site'),
                  trailing: Icon(Icons.arrow_forward_ios,
                      size: 18, color: cs.onSurfaceVariant),
                  onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => SitePage(store: s))),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class SitePage extends StatefulWidget {
  final Store store;
  const SitePage({super.key, required this.store});

  @override
  State<SitePage> createState() => _SitePageState();
}

class _SitePageState extends State<SitePage> {
  late final WebViewController _c = WebViewController()
    ..setJavaScriptMode(JavaScriptMode.unrestricted)
    ..setUserAgent(kUserAgent)
    ..loadRequest(Uri.parse(widget.store.home));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.store.name),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Concluído'),
          ),
        ],
      ),
      body: WebViewWidget(controller: _c),
    );
  }
}

// ---------------------------------------------------------------------------
// Diagnóstico
// ---------------------------------------------------------------------------

class DiagPage extends StatelessWidget {
  final Map<String, StoreResult> results;
  const DiagPage({super.key, required this.results});

  String _report() {
    final b = StringBuffer('RELATÓRIO DE DIAGNÓSTICO\n\n');
    for (final s in kStores) {
      final r = results[s.id];
      b.writeln('=== ${s.name} ===');
      if (r == null) {
        b.writeln('(sem busca ainda)\n');
        continue;
      }
      b.writeln('Situação: ${r.phase.name} | itens: ${r.items.length} | '
          '${r.ms}ms | CEP detectado: ${r.cep ?? '-'}');
      if (r.message.isNotEmpty) b.writeln('Mensagem: ${r.message}');
      b.writeln(r.debug);
    }
    return b.toString();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Diagnóstico'),
        actions: [
          IconButton(
            tooltip: 'Copiar relatório',
            icon: const Icon(Icons.copy),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: _report()));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                  content: Text('Relatório copiado. Cole na conversa.')));
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          const Text(
              'Faça uma busca e abra esta tela. Se algum mercado falhar, copie o relatório (ícone no topo) e cole na conversa.'),
          const SizedBox(height: 8),
          for (final s in kStores)
            ExpansionTile(
              title: Text(s.name),
              subtitle: Text(results[s.id] == null
                  ? 'sem busca'
                  : '${results[s.id]!.phase.name} · ${results[s.id]!.items.length} itens'),
              children: [
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: SelectableText(
                      results[s.id]?.debug.isNotEmpty == true
                          ? results[s.id]!.debug
                          : (results[s.id]?.message ?? '-'),
                      style: const TextStyle(fontSize: 12)),
                ),
              ],
            ),
        ],
      ),
    );
  }
}
