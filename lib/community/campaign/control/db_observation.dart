part of 'ownership.dart';

/// Original resource + actual SQL reader evidence. It permits only the existing
/// dbResetObserved metadata notice while admission is closing, never a body.
final class OriginalDbObservationPermit {
  OriginalDbObservationPermit._(this._broker, this._owner, this._evidence);
  final OwnershipBroker _broker;
  final OperationRecord _owner;
  final AuthDbObservation _evidence;
  String get consumerOwner => _owner.consumerOwner!;
  Map<String, Object?> payloadFor(ControlV2Transport transport) {
    if (!identical(_broker._transport, transport) ||
        !identical(_broker.active(_owner.resourceId), _owner) ||
        _owner.closed ||
        !_evidence.belongsTo(_evidence.execution.port) ||
        _owner.resourceId != _evidence.execution.identity.handle ||
        _owner.dbUuid != _evidence.expectedDbUuid ||
        _owner.consumerOwner == null ||
        _owner.startLatch != StartLatch.started ||
        _evidence.observedDbUuid == _evidence.expectedDbUuid) {
      throw const ControlV2Wait('db_observation_owner_changed');
    }
    return {
      'handle': _owner.resourceId,
      'observedDbUuid': _evidence.observedDbUuid,
    };
  }
}

extension DbObservationOwner on OwnershipBroker {
  OriginalDbObservationPermit originalDbObservation(
    OperationRecord owner,
    AuthDbObservation evidence,
  ) {
    final permit = OriginalDbObservationPermit._(this, owner, evidence);
    permit.payloadFor(controlTransport());
    return permit;
  }
}
