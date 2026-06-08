/// OCR 文本解析器：三步安全清洗与解析逻辑
/// 用于从路由器标签 OCR 文本中提取结构化资产字段
class OcrParser {
  static Map<String, String> parseRouterData(String rawText) {
    // 第一步：安全去除空格（保留换行符，仅替换普通空格）
    String text = rawText.toUpperCase().replaceAll(' ', '');

    // 第二步：黑名单降噪（剔除容易引起误判的固定格式垃圾数据）
    // 剔除 CMIIT ID (如 2018DP4633)
    text = text.replaceAll(RegExp(r'20\d{2}[A-Z]{2}\d{4,}'), '');
    // 剔除 IP 地址 (如 192.168.1.1)
    text = text.replaceAll(RegExp(r'\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}'), '');
    // 剔除电源规格 (如 12V...1A)
    text = text.replaceAll(RegExp(r'12V.*?1A'), '');

    // 第三步：重写正则提取（锚定边界）
    final result = <String, String>{};

    // 1. MAC
    final macMatch = RegExp(r'([0-9A-F]{2}[:-]){5}[0-9A-F]{2}').firstMatch(text);
    if (macMatch != null) result['MAC'] = macMatch.group(0)!;

    // 2. PON SN
    final ponMatch =
        RegExp(r'(?:PONSN|PON|SN|S/N)[:：.,-]*([A-Z0-9]{12,16})').firstMatch(text) ??
        RegExp(r'([A-Z]{4}[0-9A-Z]{8,12})').firstMatch(text);
    if (ponMatch != null) {
      result['PON_SN'] = ponMatch.group(1)!;
      text = text.replaceAll(result['PON_SN']!, ''); // 阅后即焚
    }

    // 3. SN / 设备标识号
    final snMatch = RegExp(r'(?:标识号|序列号|序列|标识|SN|S/N)[:：.,-]*([A-Z0-9]{15,24})').firstMatch(text) ??
        RegExp(r'([A-Z0-9]{16,24})').firstMatch(text);
    if (snMatch != null) {
      result['SN'] = snMatch.group(1)!;
      text = text.replaceAll(result['SN']!, ''); // 阅后即焚
    }

    // 4. 生产日期
    final dateMatch = RegExp(r'(?:日期|DATE|期)[:：.,-]*([2][0][1-3][0-9][0-1][0-9][0-3][0-9])').firstMatch(text) ??
        RegExp(r'(20[1-3][0-9](?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01]))').firstMatch(text);
    if (dateMatch != null) result['Date'] = dateMatch.group(1)!;

    // 5. 型号 Model (将剩下的已知数据全部抹除后，寻找 4-15 位英数混合符)
    String modelText = text;
    for (final k in ['MAC', 'Date']) {
      if (result.containsKey(k)) {
        modelText = modelText.replaceAll(result[k]!, '');
      }
    }
    final modelMatch =
        RegExp(r'(?:型号|类型|MODEL|NAME)[:：.,-]*([A-Z0-9\-+]{4,15})').firstMatch(modelText) ??
        RegExp(r'(?![0-9]+(?:\n|$))([A-Z0-9\-+]{4,15})').firstMatch(modelText);
    if (modelMatch != null) result['Model'] = modelMatch.group(1)!;

    return result;
  }
}
