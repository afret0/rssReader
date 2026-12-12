const weiboChainSplit = ' - 转发 @';
const weiboChainLead = '//';
const weiboQuoteLead = '- 转发 ';
const weiboRepostFiller = {'转发微博', '转发', 'Repost'};

bool isWeiboLink(String link) {
  final host = Uri.tryParse(link)?.host.toLowerCase() ?? '';
  return host == 'weibo.com' ||
      host.endsWith('.weibo.com') ||
      host == 'weibo.cn' ||
      host.endsWith('.weibo.cn');
}

typedef WeiboTitleLayer = ({String author, String text});

List<WeiboTitleLayer> weiboTitleLayers(String title) {
  final starts = <int>[];
  final nameAt = <int>[];
  var i = 0;
  while (i < title.length) {
    if (title.startsWith(weiboChainLead, i) &&
        title.startsWith('@', i + weiboChainLead.length)) {
      starts.add(i);
      nameAt.add(i + weiboChainLead.length);
      i += weiboChainLead.length + 1;
      continue;
    }
    if (title.startsWith(weiboChainSplit, i)) {
      starts.add(i);
      nameAt.add(i + weiboChainSplit.length);
      i += weiboChainSplit.length;
      continue;
    }
    i++;
  }
  if (starts.isEmpty) return [(author: '', text: title.trim())];
  final out = <WeiboTitleLayer>[];
  final head = title.substring(0, starts.first).trim();
  if (head.isNotEmpty) out.add((author: '', text: head));
  for (var k = 0; k < starts.length; k++) {
    final end = k + 1 < starts.length ? starts[k + 1] : title.length;
    final seg = title.substring(nameAt[k], end);
    final colon = seg.indexOf(':');
    if (colon < 0) {
      out.add((author: '', text: seg.trim()));
      continue;
    }
    out.add((
      author: seg.substring(0, colon).trim(),
      text: seg.substring(colon + 1).trim(),
    ));
  }
  return out;
}

String weiboReaderTitle(String title, String link) {
  if (!isWeiboLink(link)) return title;
  for (final layer in weiboTitleLayers(title)) {
    final text = layer.text;
    if (text.isNotEmpty && !weiboRepostFiller.contains(text)) return text;
  }
  return title;
}