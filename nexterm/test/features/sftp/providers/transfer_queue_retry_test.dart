import 'package:flutter_test/flutter_test.dart';
import 'package:nexterm/features/sftp/providers/transfer_provider.dart';

TransferItem _item(String id, {TransferStatus status = TransferStatus.queued}) {
  return TransferItem(
    id: id,
    fileName: '$id.bin',
    localPath: '/local/$id',
    remotePath: '/remote/$id',
    direction: TransferDirection.upload,
    status: status,
  );
}

void main() {
  group('TransferQueueNotifier retry and dismiss', () {
    test('retry only runs failed items and only once per tap transition', () {
      final notifier = TransferQueueNotifier();
      var calls = 0;
      final item = _item('t1', status: TransferStatus.failed);
      item.onRetry = () async => calls++;
      notifier.addTransfer(item);

      notifier.retry('t1');
      expect(calls, equals(1));

      notifier.updateStatus('t1', TransferStatus.active);
      notifier.retry('t1');
      expect(calls, equals(1));
    });

    test('removeTransfer drops only the target id', () {
      final notifier = TransferQueueNotifier();
      notifier.addTransfer(_item('t1'));
      notifier.addTransfer(_item('t2'));

      notifier.removeTransfer('t1');

      expect(notifier.state.map((t) => t.id), equals(['t2']));
    });
  });

  group('TransferQueueNotifier.updateProgress', () {
    test('coalesces small increments for large files but always shows resume and completion', () {
      final notifier = TransferQueueNotifier();
      notifier.addTransfer(_item('t1', status: TransferStatus.active));
      const total = 1000 * 1000 * 1000;

      notifier.updateProgress('t1', 1000000, total);
      expect(notifier.state.first.transferredBytes, equals(1000000));

      notifier.updateProgress('t1', 1000000 + 1024, total);
      expect(notifier.state.first.transferredBytes, equals(1000000));

      // A resumed upload may start below the previously shown byte count.
      notifier.updateProgress('t1', 500000, total);
      expect(notifier.state.first.transferredBytes, equals(500000));

      notifier.updateProgress('t1', total, total);
      expect(notifier.state.first.transferredBytes, equals(total));
    });
  });
}
