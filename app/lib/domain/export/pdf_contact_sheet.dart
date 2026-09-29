/// 极简 PDF 生成器 —— 只做「图片网格联系表」。
///
/// 为什么不用 `pdf` 包：见 pubspec.yaml 的注释。核心是
/// **不引入原生插件**、**产物可被单测直接断言**。
///
/// ── 本生成器支持的最小 PDF 子集 ──────────────────────────────
///   · 版本 1.4，无压缩流（图片用 DCTDecode 直通 JPEG —— 不需要解码）
///   · 每页一个内容流：一串 `q ... Q` 图片绘制块
///   · 交叉引用表（xref）+ trailer，`startxref` 指向它
///   · 中文：**PDF 标准 14 字体不含 CJK**，而嵌入中文字体需要几 MB 的
///     字体子集化逻辑。对联系表来说不值得 —— 所以文字标签走
///     **ASCII 兜底**（编码/序号/时间），品名中的中文被替换为
///     `?` 并同时在图片下方保留原始编码。报告员主要靠编码对号，
///     品名靠对照表 CSV 查。这是刻意的取舍，不是缺陷。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 一页里的一张图。
class PdfTile {
  const PdfTile({
    required this.jpegBytes,
    required this.caption,
    required this.pixelWidth,
    required this.pixelHeight,
  });

  /// 已经是 JPEG 的原始字节（原样嵌入，不重新编码）
  final Uint8List jpegBytes;

  /// 图片下方的说明（ASCII 兜底）
  final String caption;

  final int pixelWidth;
  final int pixelHeight;
}

/// 联系表版面参数。
class ContactSheetLayout {
  const ContactSheetLayout({
    this.pageWidth = 595, // A4 点（72dpi）
    this.pageHeight = 842,
    this.margin = 28,
    this.columns = 3,
    this.gap = 12,
    this.captionHeight = 16,
    this.headerHeight = 34,
    this.longEdge = 1200,
  });

  final double pageWidth;
  final double pageHeight;
  final double margin;
  final int columns;
  final double gap;
  final double captionHeight;
  final double headerHeight;

  /// 单张图的目标长边（信息用）。
  /// 实际嵌入时**不重编码** —— 重编码等于解码整图，内存峰值不可接受。
  /// 这个值只用于页眉标注与将来的降采样策略。
  final int longEdge;
}

/// 生成联系表 PDF。
///
/// [title] 与 [headerLines] 是页眉文字（ASCII 兜底）。
/// 返回完整的 PDF 字节。
Uint8List buildContactSheetPdf({
  required List<PdfTile> tiles,
  required ContactSheetLayout layout,
  required String title,
  List<String> headerLines = const [],
}) {
  final objects = <_PdfObject>[];
  final pageObjectNumbers = <int>[];

  // 对象编号：1 = Catalog, 2 = Pages, 3 = Font。
  // 之后每页 2 个对象（Page + Contents），每张图 1 个对象。
  var nextObj = 4;

  final pageCount = _pageCount(tiles.length, _perPage(layout));
  final pages = <int, List<PdfTile>>{};
  final perPage = _perPage(layout);
  for (var i = 0; i < pageCount; i++) {
    final start = i * perPage;
    final end = (start + perPage).clamp(0, tiles.length);
    pages[i] = tiles.sublist(start, end);
  }

  // Catalog / Pages / Font 占位（稍后回填 Pages 的 Kids）
  const catalogObj = 1;
  const pagesObj = 2;
  const fontObj = 3;

  for (var i = 0; i < pageCount; i++) {
    final pageObj = nextObj++;
    final contentObj = nextObj++;
    pageObjectNumbers.add(pageObj);

    final content = StringBuffer();
    content.writeln('q');
    // 页眉
    var y = layout.pageHeight - layout.margin;
    content.writeln('BT /F1 13 Tf ${_n(layout.margin)} ${_n(y)} Td '
        '(${_esc(title)}) Tj ET');
    y -= 16;
    for (final line in headerLines) {
      content.writeln('BT /F1 9 Tf ${_n(layout.margin)} ${_n(y)} Td '
          '(${_esc(line)}) Tj ET');
      y -= 12;
    }
    content.writeln('Q');

    // 图片网格
    final availW = layout.pageWidth - layout.margin * 2;
    final cellW = (availW - layout.gap * (layout.columns - 1)) / layout.columns;
    const rowGap = 12.0;
    final tileH = cellW * 0.75; // 4:3 单元格
    final rowH = tileH + layout.captionHeight + rowGap;

    final grid = pages[i]!;
    for (var idx = 0; idx < grid.length; idx++) {
      final t = grid[idx];
      final col = idx % layout.columns;
      final row = idx ~/ layout.columns;
      final x = layout.margin + col * (cellW + layout.gap);
      final top = layout.pageHeight - layout.margin - layout.headerHeight -
          row * rowH;
      final boxY = top - tileH;

      // 图片（保持比例，居中放进单元格）
      final imgObj = nextObj++;
      objects.add(_PdfObject(imgObj, _imageStream(t)));

      final scale = _fitScale(
        t.pixelWidth.toDouble(),
        t.pixelHeight.toDouble(),
        cellW,
        tileH,
      );
      final drawW = t.pixelWidth * scale;
      final drawH = t.pixelHeight * scale;
      final dx = x + (cellW - drawW) / 2;
      final dy = boxY + (tileH - drawH) / 2;

      content.writeln('q');
      content.writeln('${_n(drawW)} 0 0 ${_n(drawH)} ${_n(dx)} ${_n(dy)} cm');
      content.writeln('/Im$imgObj Do');
      content.writeln('Q');

      // 说明文字
      content.writeln('BT /F1 7.5 Tf ${_n(x)} ${_n(boxY - 10)} Td '
          '(${_esc(t.caption)}) Tj ET');
    }

    final contentBytes = latin1.encode(content.toString());
    objects.add(_PdfObject(
      pageObj,
      _bytes(_pageDict(
        contentObj: contentObj,
        fontObj: fontObj,
        layout: layout,
      )),
    ));
    objects.add(_PdfObject(contentObj, _stream(contentBytes)));
  }

  objects.add(_PdfObject(
    catalogObj,
    _bytes('<< /Type /Catalog /Pages $pagesObj 0 R >>'),
  ));
  objects.add(_PdfObject(
    pagesObj,
    _bytes('<< /Type /Pages /Count $pageCount /Kids '
        '[${pageObjectNumbers.map((n) => '$n 0 R').join(' ')}] >>'),
  ));
  objects.add(_PdfObject(
    fontObj,
    _bytes('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica '
        '/Encoding /WinAnsiEncoding >>'),
  ));

  return _assemble(objects, catalogObj);
}

List<int> _bytes(String s) => latin1.encode(s);

int _perPage(ContactSheetLayout l) {
  final availH = l.pageHeight - l.margin * 2 - l.headerHeight;
  final availW = l.pageWidth - l.margin * 2;
  final cellW = (availW - l.gap * (l.columns - 1)) / l.columns;
  final tileH = cellW * 0.75;
  final rowH = tileH + l.captionHeight + 12.0;
  final rows = (availH / rowH).floor().clamp(1, 20);
  return rows * l.columns;
}

int _pageCount(int total, int perPage) =>
    total == 0 ? 1 : ((total + perPage - 1) ~/ perPage);

double _fitScale(double pw, double ph, double bw, double bh) {
  if (pw <= 0 || ph <= 0) return 1;
  final s = (bw / pw) < (bh / ph) ? (bw / pw) : (bh / ph);
  return s;
}

String _pageDict({
  required int contentObj,
  required int fontObj,
  required ContactSheetLayout layout,
}) =>
    '<< /Type /Page /Parent 2 0 R '
    '/MediaBox [0 0 ${_n(layout.pageWidth)} ${_n(layout.pageHeight)}] '
    '/Resources << /Font << /F1 $fontObj 0 R >> >> '
    '/Contents $contentObj 0 R >>';

/// 内容流：头 + 字节 + 尾，全程按字节拼接。
List<int> _stream(List<int> bytes) {
  final head = latin1.encode('<< /Length ${bytes.length} >>\nstream\n');
  final tail = latin1.encode('\nendstream');
  return <int>[...head, ...bytes, ...tail];
}

/// 图片流：JPEG 原样嵌入（DCTDecode 直通，不解码、不重编码）。
List<int> _imageStream(PdfTile t) {
  final head = latin1.encode(
    '<< /Type /XObject /Subtype /Image '
    '/Width ${t.pixelWidth} /Height ${t.pixelHeight} '
    '/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode '
    '/Length ${t.jpegBytes.length} >>\nstream\n',
  );
  final tail = latin1.encode('\nendstream');
  return <int>[...head, ...t.jpegBytes, ...tail];
}

String _n(double v) {
  if (v == v.roundToDouble()) return v.round().toString();
  return v.toStringAsFixed(2);
}

/// PDF 字符串转义。
///
/// 同时做**非 ASCII 兜底** —— PDF 标准字体（Helvetica + WinAnsi）不含 CJK，
/// 直接塞中文会渲染成乱码。这里把所有 >0x7E 的字符替换为 `?`，
/// 保证产物在任何阅读器里都不崩、不花。
String _esc(String raw) {
  final b = StringBuffer();
  for (final r in raw.runes) {
    if (r == 0x28) {
      b.write(r'\(');
    } else if (r == 0x29) {
      b.write(r'\)');
    } else if (r == 0x5C) {
      b.write(r'\\');
    } else if (r >= 0x20 && r <= 0x7E) {
      b.writeCharCode(r);
    } else {
      b.write('?');
    }
  }
  return b.toString();
}

class _PdfObject {
  _PdfObject(this.number, this.body);
  final int number;

  /// 对象体。用**字节**而不是字符串 —— 图片流里是 JPEG 原始字节，
  /// 一旦经过 String 往返，`0x80~0xFF` 区间与 NUL 都可能被破坏，
  /// 而且若恰好出现字面量 `endstream` 会让阅读器提前截断。
  final List<int> body;
}

/// 拼装 PDF：头部 + 各对象依次排列 + xref + trailer。
Uint8List _assemble(List<_PdfObject> objects, int rootObj) {
  objects.sort((a, b) => a.number.compareTo(b.number));

  final out = BytesBuilder();
  out.add(latin1.encode('%PDF-1.4\n'));
  // 二进制标记，提示这是一个二进制文件（阅读器据此不做行尾转换）
  out.add(Uint8List.fromList([0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A]));

  final offsets = <int, int>{};
  for (final o in objects) {
    offsets[o.number] = out.length;
    out.add(latin1.encode('${o.number} 0 obj\n'));
    out.add(o.body);
    // stream 结尾自带 \nendstream，这里再补一个换行保证 `endobj` 独占一行
    out.add(latin1.encode('\nendobj\n'));
  }

  final xrefPos = out.length;
  final maxNum = objects.isEmpty ? 0 : objects.last.number;
  final buf = StringBuffer();
  buf.writeln('xref');
  buf.writeln('0 ${maxNum + 1}');
  buf.writeln('0000000000 65535 f ');
  for (var i = 1; i <= maxNum; i++) {
    final off = offsets[i];
    if (off == null) {
      // 被跳过的编号（正常构建不会出现）→ 写成空对象占位，保证 xref 连续
      buf.writeln('0000000000 65535 f ');
    } else {
      buf.writeln('${off.toString().padLeft(10, '0')} 00000 n ');
    }
  }
  buf.writeln('trailer');
  buf.writeln('<< /Size ${maxNum + 1} /Root $rootObj 0 R >>');
  buf.writeln('startxref');
  buf.writeln('$xrefPos');
  buf.writeln('%%EOF');

  out.add(latin1.encode(buf.toString()));
  return out.toBytes();
}

/// 从 JPEG 字节里读出宽高（不解码像素，只读 SOF 段）。
///
/// 之所以自己读：`image` 包的 `decodeJpg` 会整图解码，几百张联系表
/// 会直接把内存打爆。这里只需要两个整数。
class JpegSize {
  const JpegSize(this.width, this.height);
  final int width;
  final int height;
}

/// 解析 JPEG 尺寸。失败返回 null（调用方退化处理）。
JpegSize? readJpegSize(Uint8List b) {
  if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
  var i = 2;
  while (i + 9 < b.length) {
    if (b[i] != 0xFF) {
      i++;
      continue;
    }
    final marker = b[i + 1];
    // SOF0..SOF15（跳过 DHT=C4, JPG=C8, DAC=CC）
    if (marker >= 0xC0 &&
        marker <= 0xCF &&
        marker != 0xC4 &&
        marker != 0xC8 &&
        marker != 0xCC) {
      final h = (b[i + 5] << 8) | b[i + 6];
      final w = (b[i + 7] << 8) | b[i + 8];
      if (w > 0 && h > 0) return JpegSize(w, h);
      return null;
    }
    if (marker == 0xD8 || marker == 0xD9) {
      i += 2;
      continue;
    }
    if (i + 3 >= b.length) break;
    final segLen = (b[i + 2] << 8) | b[i + 3];
    if (segLen < 2) return null;
    i += 2 + segLen;
  }
  return null;
}

/// 读文件字节的小工具（避免每个调用点都写异常处理）。
Future<Uint8List?> tryReadBytes(String path) async {
  try {
    final f = File(path);
    if (!await f.exists()) return null;
    return await f.readAsBytes();
  } catch (_) {
    return null;
  }
}
