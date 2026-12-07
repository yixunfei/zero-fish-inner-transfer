import 'dart:async';

import 'discovery.dart';
import 'models.dart';
import 'transfer_service.dart';

const _probeInterval = Duration(seconds: 2);
const _recheckAfter = Duration(seconds: 12);
const _renewPriorityAfter = Duration(seconds: 18);
const _expireAfter = Duration(seconds: 24);

typedef _Candidate = (String, Endpoint);

class _PendingProbe {
  _PendingProbe(this.candidate);

  final _Candidate candidate;
  final cancellation = TransferCancellation();
  bool invalidated = false;

  void invalidate() {
    if (invalidated) return;
    invalidated = true;
    cancellation.cancel();
  }
}

class NearbyVerification {
  NearbyVerification({
    required this.probe,
    required this.update,
    this.identify,
    this._elapsed,
  });

  final Future<PeerIdentity?> Function(Endpoint, String, TransferCancellation)
  probe;
  final Future<PeerIdentity?> Function(Endpoint, String, TransferCancellation)?
  identify;
  final void Function() update;
  final _clock = Stopwatch()..start();
  final Duration Function()? _elapsed;
  final _checks = <_Candidate, ({Duration at, PeerIdentity? peer})>{};
  _PendingProbe? _running;
  var _nextProbe = Duration.zero;

  Duration get _now => _elapsed?.call() ?? _clock.elapsed;

  PeerIdentity? peer(NearbyDevice device) =>
      _checks[(device.id, device.endpoint)]?.peer;

  void reset() {
    _running?.invalidate();
    _checks.clear();
    _nextProbe = Duration.zero;
  }

  bool refresh(
    List<NearbyDevice> devices, {
    required bool enabled,
    required Set<String> pairedNames,
  }) {
    final now = _now;
    final present = {
      for (final device in devices) (device.id, device.endpoint),
    };
    if (_running case final pending?
        when !present.contains(pending.candidate)) {
      pending.invalidate();
    }
    var changed = false;
    _checks.removeWhere((candidate, _) => !present.contains(candidate));
    _checks.updateAll((_, check) {
      if (check.peer == null || now - check.at < _expireAfter) return check;
      changed = true;
      return (at: check.at, peer: null);
    });
    if (!enabled || _running != null || now < _nextProbe) {
      return changed;
    }

    NearbyDevice? next;
    var oldest = now;
    var nextNeedsRenewal = false;
    for (final device in devices) {
      if (pairedNames.isEmpty &&
          (!device.supportsIdentity || identify == null)) {
        continue;
      }
      final check = _checks[(device.id, device.endpoint)];
      if (check != null && now - check.at < _recheckAfter) continue;
      // Unchecked endpoints must not delay a healthy verified route past expiry.
      final needsRenewal =
          check != null &&
          check.peer != null &&
          now - check.at >= _renewPriorityAfter;
      if (nextNeedsRenewal && !needsRenewal) continue;
      final last = check?.at ?? const Duration(microseconds: -1);
      if ((needsRenewal && !nextNeedsRenewal) ||
          last < oldest ||
          (last == oldest &&
              pairedNames.contains(device.name) &&
              !pairedNames.contains(next?.name))) {
        next = device;
        oldest = last;
        nextNeedsRenewal = needsRenewal;
      }
    }
    if (next != null) unawaited(_verify(next));
    return changed;
  }

  Future<void> _verify(NearbyDevice device) async {
    final candidate = (device.id, device.endpoint);
    final pending = _running = _PendingProbe(candidate);
    _nextProbe = _now + _probeInterval;
    try {
      final (id, endpoint) = candidate;
      final check = device.supportsIdentity ? identify ?? probe : probe;
      PeerIdentity? identity;
      try {
        identity = await check(endpoint, id, pending.cancellation);
      } on Exception {
        // A failed probe expires the old identity and uses the normal retry interval.
      }
      if (pending.invalidated) return;
      final previous = _checks[candidate]?.peer;
      _checks[candidate] = (at: _now, peer: identity);
      if (previous?.fingerprint != identity?.fingerprint ||
          previous?.name != identity?.name ||
          previous?.device?.deviceName != identity?.device?.deviceName ||
          previous?.device?.model != identity?.device?.model ||
          previous?.device?.system != identity?.device?.system) {
        update();
      }
    } finally {
      _running = null;
    }
  }
}
