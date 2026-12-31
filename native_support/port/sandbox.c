/* Blood keeps the name `main` for itself, so this is where the program behind a port starts. */
#include "bly_sandbox.h"
int BLY_MAIN(int argc, char **argv);
int main(int argc, char **argv) { return BLY_MAIN(argc, argv); }
const char *bly_sandbox_after_load(const char *caps, char **paths) { return bly_sandbox_after(caps, paths); }
