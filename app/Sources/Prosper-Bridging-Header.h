// #3696: ONNX Runtime's C API, for VoiceEngine. The Mac app doesn't link it.
#include <TargetConditionals.h>
#if !TARGET_OS_MACCATALYST
#include <onnxruntime/onnxruntime_c_api.h>
#endif
