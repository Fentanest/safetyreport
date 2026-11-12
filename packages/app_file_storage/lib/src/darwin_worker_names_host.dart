import 'dart:isolate';

SendPort? _port;
SendPort? lookupWorkerObserver() => _port;
bool publishWorkerObserver(SendPort port) {
  if (_port != null) return false;
  _port = port;
  return true;
}
