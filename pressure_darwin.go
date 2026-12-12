package main

/*
#include <dispatch/dispatch.h>

extern void pressureChanged(unsigned long event);
static void receivePressure(void *context) {
    pressureChanged(dispatch_source_get_data((dispatch_source_t)context));
}

// One dispatch source lives for the lifetime of the daemon.
static int monitorPressure(void) {
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    if (!source) return 0;
    dispatch_set_context(source, source);
    dispatch_source_set_event_handler_f(source, receivePressure);
    dispatch_resume(source);
    return 1;
}
*/
import "C"

import "sync/atomic"

var observed atomic.Pointer[pool]

func monitor(p *pool) bool {
	observed.Store(p)
	return C.monitorPressure() != 0
}

//export pressureChanged
func pressureChanged(event C.ulong) {
	level := normal
	if event&C.DISPATCH_MEMORYPRESSURE_CRITICAL != 0 {
		level = critical
	} else if event&C.DISPATCH_MEMORYPRESSURE_WARN != 0 {
		level = warning
	}
	observed.Load().pressure(level)
}
