#ifndef RUNNER_STARTUP_LOG_H_
#define RUNNER_STARTUP_LOG_H_

#include <string>

namespace startup_log {

// Records that the engine or window could not be created, in the launcher.log
// that Dart writes to. Returns the file written, or empty when none was.
std::wstring RecordEngineFailure();

}  // namespace startup_log

#endif  // RUNNER_STARTUP_LOG_H_
