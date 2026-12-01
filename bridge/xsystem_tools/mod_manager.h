#pragma once
#include <cstddef>
#include <string>

extern "C" int aether_game_zip_extract(const char *source_utf8, const char *destination_utf8,
                                       char *error_utf8, size_t error_size);

namespace aether::xsystem {
// Runs on a worker thread. Results are JSON: {ok, error, detail, mods}.
// Only files recorded in the game-local manifest may be restored or removed.
std::string mod_operation(const std::string &game_root,
                          const std::string &operation,
                          const std::string &argument = {});
}
