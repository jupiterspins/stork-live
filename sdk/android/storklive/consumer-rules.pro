# Stork Live needs no keep rules: it uses no reflection, no JNI and no serialisation, and a StorkLiveView named in a layout file
# is kept by the rules the Android build tools generate for layouts. (The demo is built with R8 and runs.)
# bindLifecycle (StorkLiveLifecycle) refers to androidx.lifecycle, which the library is compiled against but does not bring in.
# An app without it never calls bindLifecycle; this keeps R8 from failing on the missing classes.
-dontwarn androidx.lifecycle.**
