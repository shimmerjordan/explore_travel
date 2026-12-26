// 「附近手账」弹层。
part of 'map_screen.dart';

/// 离 [here] 五公里以内的手账，近的在前。[onOpen] 收到点中的那条，[onNew] 是新建。
void _showNearbyJournals(
  BuildContext context, {
  required UserFix here,
  required List<db_t.JournalEntry> near,
  required ValueChanged<db_t.JournalEntry> onOpen,
  required VoidCallback onNew,
}) {
  void close() => Navigator.of(context, rootNavigator: true).pop();
  showAppSheet<void>(
    context: context,
    title: near.isEmpty ? '附近 5 公里还没有手账' : '附近 5 公里 ${near.length} 条手账',
    scrollable: false,
    builder: (context) => ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
      children: [
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
          icon: const Icon(Icons.add_rounded, size: 18),
          label: const Text('在这里写一条'),
          onPressed: () {
            close();
            onNew();
          },
        ),
        const SizedBox(height: 12),
        for (final j in near)
          _JournalCard(
            entry: j,
            distanceMeters: haversineMeters(here.lat, here.lng, j.lat, j.lng),
            onTap: () {
              close();
              onOpen(j);
            },
          ),
      ],
    ),
  );
}
