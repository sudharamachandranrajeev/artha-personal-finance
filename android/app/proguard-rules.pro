# ML Kit text recognition: only the bundled Latin model ships. The plugin
# also names the Chinese, Devanagari, Japanese and Korean recognisers, which
# are separate downloads Artha does not include, so R8 must not expect them.
-dontwarn com.google.mlkit.vision.text.chinese.**
-dontwarn com.google.mlkit.vision.text.devanagari.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**
