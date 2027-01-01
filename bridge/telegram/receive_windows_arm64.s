#include "textflag.h"

TEXT ·receiveAdapterAddr(SB),NOSPLIT,$0-8
	MOVD $receiveDouble<>(SB), R0
	MOVD R0, ret+0(FP)
	RET

// SyscallN passes (td_receive, timeout bits) in R0/R1. Windows ARM64
// expects the double in D0. Tail-call td_receive on the same system stack.
TEXT receiveDouble<>(SB),NOSPLIT|NOFRAME,$0
	FMOVD R1, F0
	JMP (R0)
