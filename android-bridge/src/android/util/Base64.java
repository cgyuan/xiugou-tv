package android.util;

/**
 * Android {@code android.util.Base64} 的桥接实现。
 *
 * <p><b>为什么必须宽容解码</b>：Android 的解码器会**丢弃**所有不在 base64 字母表里的
 * 字符，而 {@code java.util.Base64.getDecoder()} 遇到这类字符直接抛
 * {@code IllegalArgumentException}。载荷代码是按 Android 语义写的，常见写法是把一个
 * JSON 字符串字面量（带首尾双引号）连同引号一起丢给解码器：
 *
 * <pre>
 *   // 服务端返回 body = "87nrGib...60JM="   （302 字节，首尾各一个双引号）
 *   Cipher c = Cipher.getInstance("AES/ECB/PKCS5Padding");
 *   c.doFinal(Base64.decode(body, Base64.DEFAULT));   // Android: 跳过引号 -> 224 字节
 * </pre>
 *
 * <p>严格解码会失败，而旧实现失败后**静默返回 {@code new byte[0]}**，于是
 * {@code Cipher.doFinal(new byte[0])} 抛出
 * {@code IllegalBlockSizeException: last block incomplete in decryption}——
 * 一个看起来像「密钥/算法不对」、实则与加解密毫无关系的错误
 * （KTV 站源 {@code csp_MusicAiIKtvGuard} 就是被这个卡住）。
 *
 * <p>所以这里恢复 Android 的行为：先剔除非字母表字符，再解码；确实无法解码时
 * 抛 {@code IllegalArgumentException("bad base-64")}，与 Android 一致，不再吞掉错误。
 */
public class Base64 {
    public static final int DEFAULT = 0;
    public static final int NO_PADDING = 1;
    public static final int NO_WRAP = 2;
    public static final int CRLF = 4;
    public static final int URL_SAFE = 8;

    public static byte[] decode(String str, int flags) {
        // Android 对 null 抛 NPE；这里保持历史行为（返回空数组），避免影响既有载荷。
        if (str == null) return new byte[0];
        final boolean urlSafe = (flags & URL_SAFE) != 0;
        final String clean = sanitize(str, urlSafe);
        if (clean.isEmpty()) return new byte[0];
        try {
            return java.util.Base64.getDecoder().decode(pad(clean));
        } catch (IllegalArgumentException e) {
            throw new IllegalArgumentException("bad base-64");
        }
    }

    public static byte[] decode(byte[] input, int flags) {
        if (input == null) return new byte[0];
        return decode(new String(input, java.nio.charset.StandardCharsets.UTF_8), flags);
    }

    /**
     * 按 Android 语义剔除非法字符：只保留字母表内字符，URL_SAFE 时把 {@code -_}
     * 映射成 {@code +/}。引号、空白、换行等一律丢弃。
     */
    private static String sanitize(String str, boolean urlSafe) {
        final StringBuilder out = new StringBuilder(str.length());
        for (int i = 0; i < str.length(); i++) {
            final char c = str.charAt(i);
            if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
                    || c == '+' || c == '/') {
                out.append(c);
            } else if (urlSafe && c == '-') {
                out.append('+');
            } else if (urlSafe && c == '_') {
                out.append('/');
            }
            // 其余字符（包括 '='）在这里丢弃，由 pad 统一补齐
        }
        return out.toString();
    }

    /**
     * 补齐到 4 的倍数：Android 允许省略末尾 padding；长度余 1 说明末字符无法成组，
     * 按 Android 的做法丢弃它而不是报错。
     */
    private static String pad(String clean) {
        final int rem = clean.length() % 4;
        if (rem == 0) return clean;
        if (rem == 1) return clean.substring(0, clean.length() - 1);
        if (rem == 2) return clean + "==";
        return clean + "=";
    }

    /**
     * 编码。注意：Android 的 {@code DEFAULT} 会按 76 字符折行，本实现**不折行**
     * （NO_WRAP 语义）。这是既有的、已被现网载荷接受的偏差，改动它会让已经能用的
     * 站源换行后对不上签名，所以保持不动。
     */
    public static String encodeToString(byte[] input, int flags) {
        if (input == null) return "";
        if ((flags & URL_SAFE) != 0) {
            return java.util.Base64.getUrlEncoder().encodeToString(input);
        }
        return java.util.Base64.getEncoder().encodeToString(input);
    }

    public static byte[] encode(byte[] input, int flags) {
        if (input == null) return new byte[0];
        if ((flags & URL_SAFE) != 0) {
            return java.util.Base64.getUrlEncoder().encode(input);
        }
        return java.util.Base64.getEncoder().encode(input);
    }
}
