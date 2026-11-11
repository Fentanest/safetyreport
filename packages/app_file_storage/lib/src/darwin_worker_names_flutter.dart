import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

const _name = 'sr.storage.io_exit_observer.v1';
SendPort? lookupWorkerObserver() => IsolateNameServer.lookupPortByName(_name);
bool publishWorkerObserver(SendPort port) =>
    IsolateNameServer.registerPortWithName(port, _name);
