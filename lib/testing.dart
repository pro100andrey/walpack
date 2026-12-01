/// Test utilities for code built on `walpack`: in-memory multi-handle
/// storage, durability simulation, and fault injection. Platform independent.
library;

export 'src/backend/memory_backend.dart'
    show FaultInjectionBackend, InjectedFaultException, MemoryStorageBackend;
export 'src/testing/shared_memory.dart' show SharedMemoryStorage;
