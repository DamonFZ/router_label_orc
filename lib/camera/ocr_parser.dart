/// OCR 文本解析器：双引擎正则匹配逻辑
/// 用于从路由器标签 OCR 文本中提取结构化资产字段
class OcrParser {
  static Map<String, String> parseRouterData(String rawText) {
    // 预处理：转大写，剔除所有空格，消除 OCR 引入的间距干扰
    String text = rawText.toUpperCase().replaceAll(RegExp(r'\s+'), '');
    final result = <String, String>{};

    // 1. MAC 地址 (物理轮廓：极其稳定)
    final macMatch = RegExp(r'([0-9A-F]{2}[:-]){5}[0-9A-F]{2}', caseSensitive: false).firstMatch(text);
    if (macMatch != null) result['MAC'] = macMatch.group(0)!;

    // 2. 生产日期 (关键字 + 物理轮廓：8位数字以20开头)
    final dateMatch =
        RegExp(r'(?:日期|DATE|期)[:：.,-]*([2][0][1-3][0-9][0-1][0-9][0-3][0-9])', caseSensitive: false)
            .firstMatch(text) ??
        RegExp(r'20[1-3][0-9](?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])', caseSensitive: false)
            .firstMatch(text);
    if (dateMatch != null) result['Date'] = dateMatch.group(0)!;

    // 3. PON SN (特征：包含12-16位大写字母和数字)
    // 先尝试带前缀匹配
    var ponMatch = RegExp(r'(?:PONSN|PON|SN|S/N)[:：.,-]*([A-Z0-9]{12,16})', caseSensitive: false)
        .firstMatch(text);
    // 如果没找到，纯物理轮廓匹配：寻找以常见厂商代码开头或满足长度的英数混合串
    ponMatch ??= RegExp(r'([A-Z]{4}[0-9A-Z]{8,12})', caseSensitive: false).firstMatch(text);
    if (ponMatch != null) {
      result['PON_SN'] = ponMatch.group(1)!;
      // 匹配到后将其抹除，防止干扰普通 SN 和设备标识号
      text = text.replaceAll(result['PON_SN']!, '');
    }

    // 4. SN / 设备标识号 (特征：极长的英数混合串，通常 16-24 位)
    // 兼容中文"标识号"、"序列号"以及英文"SN"
    final snMatch = RegExp(r'(?:标识号|序列号|序列|标识|SN|S/N)[:：.,-]*([A-Z0-9]{15,24})',
            caseSensitive: false)
        .firstMatch(text)
        // 物理轮廓回退：直接找一段 16 位以上的英数混合串
        ?? RegExp(r'([A-Z0-9]{16,24})', caseSensitive: false).firstMatch(text);
    if (snMatch != null) result['SN'] = snMatch.group(1)!;

    // 5. 产品型号 (最难，依赖前面的抹除)
    // 把已经识别出来的 MAC, SN 等长字符串全部从文本中删掉，防止型号正则抓错
    String modelText = text;
    for (final v in result.values) {
      modelText = modelText.replaceAll(v, '');
    }

    // 此时剩下的文本中，寻找型号前缀，或寻找包含字母的 4-15 位字符串
    final modelMatch = RegExp(r'(?:型号|类型|MODEL|NAME)[:：.,-]*([A-Z0-9\-+]{4,15})',
            caseSensitive: false)
        .firstMatch(modelText)
        // 物理轮廓回退：寻找包含至少一个字母，长度5-15的字符串（排除纯数字的条形码）
        ?? RegExp(r'(?![0-9]+$)([A-Z0-9\-+]{5,15})', caseSensitive: false).firstMatch(modelText);
    if (modelMatch != null) result['Model'] = modelMatch.group(1)!;

    return result;
  }
}
