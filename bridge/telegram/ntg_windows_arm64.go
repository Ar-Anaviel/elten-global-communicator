package main

// Set at link time only for a reviewed ARM64 DLL. A build without a pin
// remains a native TDLib messaging client even on systems without emulation.
var ntgDLLHash string

const ntgMachine = 0xaa64 // IMAGE_FILE_MACHINE_ARM64
