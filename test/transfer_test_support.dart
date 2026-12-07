part of 'transfer_test.dart';

class _SelectiveChatHistory extends ChatHistory {
  _SelectiveChatHistory(super.file, this.beforeSave);
  final void Function(ChatEntry) beforeSave;

  @override
  Future<bool> save(ChatEntry entry) async {
    beforeSave(entry);
    return super.save(entry);
  }
}

class _ObservedPairingLink extends SecureLink {
  _ObservedPairingLink(super.socket);

  final peerConfirmed = Completer<void>();

  @override
  Future<Map<String, Object?>> receive(
    Set<String> expected, {
    Duration? headerTimeout = idleTimeout,
  }) async {
    final message = await super.receive(expected, headerTimeout: headerTimeout);
    if (message['type'] == 'confirmation' && message['accepted'] == true) {
      peerConfirmed.complete();
    }
    return message;
  }
}

class _FailAfterPublish extends ReceiptJournal {
  _FailAfterPublish(super.directory);

  @override
  Future<void> save(
    String fingerprint,
    BatchReceipt receipt, {
    List<ItemOffer> offers = const [],
    Map<int, String> savedLocations = const {},
    String? publishingLocation,
    bool preserveHistoryOrder = false,
  }) async {
    if (receipt.items.length == 2 && receipt.publishing == false) {
      throw const FileSystemException('fixture: receipt storage error');
    }
    await super.save(
      fingerprint,
      receipt,
      offers: offers,
      savedLocations: savedLocations,
      publishingLocation: publishingLocation,
      preserveHistoryOrder: preserveHistoryOrder,
    );
  }
}

class _PauseReceiptRead extends ReceiptJournal {
  _PauseReceiptRead(super.directory, this.id);

  final String id;
  final started = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<BatchReceipt?> find(String fingerprint, String id) async {
    if (id == this.id && !started.isCompleted) {
      started.complete();
      await resume.future;
    }
    return super.find(fingerprint, id);
  }
}

class _PauseInitialReceipt extends ReceiptJournal {
  _PauseInitialReceipt(super.directory);

  final saved = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> save(
    String fingerprint,
    BatchReceipt receipt, {
    List<ItemOffer> offers = const [],
    Map<int, String> savedLocations = const {},
    String? publishingLocation,
    bool preserveHistoryOrder = false,
  }) async {
    await super.save(
      fingerprint,
      receipt,
      offers: offers,
      savedLocations: savedLocations,
      publishingLocation: publishingLocation,
      preserveHistoryOrder: preserveHistoryOrder,
    );
    if (!saved.isCompleted && receipt.items.isEmpty && !receipt.complete) {
      saved.complete();
      await resume.future;
    }
  }
}

class _PauseBeforePublish extends ReceiptJournal {
  _PauseBeforePublish(super.directory);

  final marked = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> save(
    String fingerprint,
    BatchReceipt receipt, {
    List<ItemOffer> offers = const [],
    Map<int, String> savedLocations = const {},
    String? publishingLocation,
    bool preserveHistoryOrder = false,
  }) async {
    await super.save(
      fingerprint,
      receipt,
      offers: offers,
      savedLocations: savedLocations,
      publishingLocation: publishingLocation,
      preserveHistoryOrder: preserveHistoryOrder,
    );
    if (receipt.items.length == 1 &&
        receipt.publishing == true &&
        !marked.isCompleted) {
      marked.complete();
      await resume.future;
    }
  }
}

class _DiskFullDestination extends ReceivedFiles {
  _DiskFullDestination(ReceivedFiles destination)
    : super(
        destination.directory,
        destination.availableBytes,
        destination.partials,
      );

  final writeFailed = Completer<File>();
  final discarded = Completer<void>();
  int _stages = 0;

  @override
  Future<StagedFile> stage() async {
    final stage = await super.stage();
    if (++_stages != 2) return stage;
    final partial = await directory.list().firstWhere(
      (file) => partialFilePattern.hasMatch(p.basename(file.path)),
    );
    return _DiskFullStage(stage, this, partial as File);
  }
}

class _DiskFullStage implements StagedFile {
  _DiskFullStage(this.stage, this.destination, this.file);

  final StagedFile stage;
  final _DiskFullDestination destination;
  final File file;
  bool written = false;

  @override
  String get location => stage.location;

  @override
  Future<void> write(Uint8List bytes) async {
    if (!written) {
      await stage.write(bytes);
      written = true;
      return;
    }
    destination.writeFailed.complete(file);
    throw FileSystemException(
      'fixture: disk full',
      file.path,
      OSError('disk full', Platform.isWindows ? 112 : 28),
    );
  }

  @override
  Future<void> finish() => stage.finish();

  @override
  Future<ReceivedFile> publish(String name) => stage.publish(name);

  @override
  Future<void> discard() async {
    await stage.discard();
    destination.discarded.complete();
  }
}

class _GatedPreflight extends ReceivedFiles {
  _GatedPreflight(ReceivedFiles destination)
    : super(
        destination.directory,
        destination.availableBytes,
        destination.partials,
      );

  final started = Completer<void>();
  final release = Completer<void>();
  final finished = Completer<void>();

  @override
  Future<bool> hasSpace(int bytes) async {
    if (started.isCompleted) return super.hasSpace(bytes);
    started.complete();
    try {
      await release.future;
      return await super.hasSpace(bytes);
    } finally {
      finished.complete();
    }
  }
}

class _StageHooksDestination extends ReceivedFiles {
  _StageHooksDestination(
    ReceivedFiles destination, {
    this.hookStage = 1,
    this.afterStage,
    this.beforeWrite,
    this.beforeFinish,
    this.beforePublish,
    this.afterPublish,
    this.beforeDiscard,
    this.onDiscard,
  }) : super(
         destination.directory,
         destination.availableBytes,
         destination.partials,
       );

  final int hookStage;
  final Future<void> Function()? afterStage;
  final Future<void> Function()? beforeWrite;
  final Future<void> Function()? beforeFinish;
  final Future<void> Function()? beforePublish;
  final Future<void> Function()? afterPublish;
  final Future<void> Function()? beforeDiscard;
  final void Function()? onDiscard;
  int _stagedCount = 0;

  @override
  Future<StagedFile> stage() async {
    final staged = await super.stage();
    if (++_stagedCount != hookStage) return staged;
    await afterStage?.call();
    return _StageHooks(staged, this);
  }
}

class _StageHooks implements StagedFile {
  _StageHooks(this.staged, this.hooks);

  final StagedFile staged;
  final _StageHooksDestination hooks;

  @override
  String get location => staged.location;

  @override
  Future<void> write(Uint8List bytes) async {
    await hooks.beforeWrite?.call();
    await staged.write(bytes);
  }

  @override
  Future<void> finish() async {
    await hooks.beforeFinish?.call();
    await staged.finish();
  }

  @override
  Future<ReceivedFile> publish(String name) async {
    await hooks.beforePublish?.call();
    final file = await staged.publish(name);
    await hooks.afterPublish?.call();
    return file;
  }

  @override
  Future<void> discard() async {
    await hooks.beforeDiscard?.call();
    await staged.discard();
    hooks.onDiscard?.call();
  }
}

SendItem _file(String name, List<int> bytes) => SendItem(
  ItemOffer(ItemKind.file, name, bytes.length),
  () => Stream.value(bytes),
);

class _Device {
  _Device(this.name, Directory root)
    : destination = ReceivedFiles(
        Directory(p.join(root.path, 'received')),
        (_) => maxBatchBytes,
        ReceivePartials(Directory(p.join(root.path, 'receive-partials'))),
      ),
      journal = ReceiptJournal(Directory(p.join(root.path, 'receipts')));

  final String name;
  final ReceivedFiles destination;
  final ReceiptJournal journal;
  final identity = DeviceIdentity.generate();
  final trusted = <String>{};
  final auto = <String>{};
  final codes = <String>[];
  bool acceptPair = true;
  bool acceptOffer = true;
  bool receiveEnabled = true;
  int approvals = 0;
  IncomingTransfer? incoming;
  void Function(UserDecision)? onPair;
  Future<void> Function()? beforeRemember;
  Future<void> Function()? afterRemember;
  void Function(UserDecision)? onOffer;
  void Function(IncomingTransfer)? onUpdate;
  late TransferService service;

  Endpoint get endpoint =>
      Endpoint(InternetAddress.loopbackIPv4, service.port!);

  Future<void> start({
    ReceiptJournal? receiptJournal,
    ResumeStore? resumeStore,
    ReceiveDestination? receiveDestination,
    ReceiveDestination Function()? currentReceiveDestination,
    InternetAddress? bindAddress,
    Future<IncomingRoute> Function(Socket)? incomingRoute,
    void Function(PeerIdentity, InternetAddress)? onAuthenticated,
    DeviceDescription? deviceDescription,
    void Function(PeerIdentity, Endpoint)? onContact,
    Future<void> Function(PeerIdentity, ChatMessage)? onChat,
    int port = 0,
  }) async {
    service = TransferService(
      PairingProtocol(
        identity: identity,
        name: () => name,
        isPaired: trusted.contains,
        remember: (peer) async {
          if (beforeRemember case final write?) await write();
          trusted.add(peer.fingerprint);
          await afterRemember?.call();
        },
        ask: (_, code) {
          codes.add(code);
          final decision = UserDecision(dismiss: () {});
          if (onPair case final answer?) {
            answer(decision);
          } else {
            decision.resolve(acceptPair);
          }
          return decision;
        },
      ),
      Receiver(
        available: () => receiveEnabled,
        autoAccept: auto.contains,
        destination:
            currentReceiveDestination ??
            () => receiveDestination ?? destination,
        ask: (job) {
          approvals++;
          final decision = UserDecision(dismiss: () {});
          if (onOffer case final ask?) {
            ask(decision);
          } else {
            decision.resolve(acceptOffer);
          }
          return decision;
        },
        update: (job) {
          incoming = job;
          onUpdate?.call(job);
        },
        onAuthenticated: onAuthenticated ?? (_, _) {},
        incomingRoute: incomingRoute,
        deviceDescription: deviceDescription,
        onContact: onContact,
        onChat: onChat,
      ),
      receiptJournal ?? journal,
      resumeStore: resumeStore,
    );
    await service.start(
      address: bindAddress ?? InternetAddress.loopbackIPv4,
      port: port,
    );
  }

  Future<OutgoingTransfer> send(
    _Device target,
    List<SendItem> items, {
    String? id,
    String? expectedFingerprint,
  }) async {
    final job = OutgoingTransfer(
      endpoint: target.endpoint,
      items: items,
      id: id,
      expectedFingerprint: expectedFingerprint,
    );
    await service.send(job, update: () {});
    return job;
  }
}
