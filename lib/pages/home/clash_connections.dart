import 'package:clashy/pages/home/widget/home_bottom_padding.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:common/common.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'controller/clash_connection_controller.dart';

class ClashConnections extends StatefulWidget {
  const ClashConnections({super.key});

  @override
  State<ClashConnections> createState() => _ClashConnectionsState();
}

class _ClashConnectionsState extends State<ClashConnections> {
  ClashConnectionController get clashConnectionsNotifier =>
      ClashConnectionController.provider.watch(context);

  late ScrollController controller;
  final searchController = TextEditingController();
  @override
  void initState() {
    super.initState();
    controller = ScrollController();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
  }

  @override
  void dispose() {
    controller.dispose();
    searchController.dispose();
    super.dispose();
  }

  void onVisibilityChanged(VisibilityInfo info) {
    clashConnectionsNotifier.toggle(info.visibleFraction > 0);
  }

  @override
  Widget build(BuildContext context) {
    final border = ShapedInputBorder(
      borderSide: .new(color: Color.fromARGB(255, 46, 102, 255), width: 2.r),
      shape: StadiumBorder(),
    );
    final borderNone = ShapedInputBorder(
      borderSide: .new(color: Color.fromARGB(255, 80, 80, 80), width: 1.5.r),
      shape: StadiumBorder(),
    );

    final search = TextField(
      controller: searchController,
      style: .new(color: Color(0xFF333333), fontSize: 15.sp, fontWeight: .w500),
      textAlignVertical: TextAlignVertical.center,
      decoration: .new(
        isCollapsed: true,
        hintText: 'Search',
        hintStyle: .new(
          color: Color(0xFF999999),
          fontSize: 16.sp,
          fontWeight: .w500,
        ),
        border: border,
        enabledBorder: borderNone,
        focusedBorder: border,
        isDense: true,
        contentPadding: .symmetric(vertical: 10, horizontal: 12),
        suffixIcon: ((BuildContext context) =>
            searchController.al.watch(context).text.isEmpty
                ? const SizedBox()
                : Container(
                    padding: .only(right: 6.w),
                    child: GestureDetector(
                      onTap: () {
                        searchController.clear();
                      },
                      child: Icon(Icons.clear, size: 20, color: Colors.grey),
                    ),
                  )).ns,
      ),
    );

    final bottom = HomeBottomPadding.homePadding(context);

    return Scaffold(
      backgroundColor: const Color(0xFFF0F0F0),
      body: VisibilityDetector(
        key: ValueKey('connections'),
        onVisibilityChanged: onVisibilityChanged,
        child: Column(
          children: [
            Container(
              color: Colors.white,
              padding: .symmetric(horizontal: 12.w, vertical: 8.h),
              child: SafeArea(bottom: false, child: search),
            ),
            Expanded(
              child: ((BuildContext context) {
                final data = clashConnectionsNotifier.connectionsRaw.watch(
                  context,
                );
                final search = searchController.al.watch(context).text.trim();
                var connections = data?.connections ?? const [];
                if (search.isNotEmpty) {
                  connections = connections.where((item) {
                    if (item == null) return false;
                    final metadata = item.metadata;
                    final destination = metadata?.host?.isNotEmpty == true
                        ? metadata!.host!
                        : metadata?.destinationIP ?? 'Unknown destination';
                    return destination.contains(search);
                  }).toList();
                }

                final body = SliverList.builder(
                  itemCount: connections.length,
                  itemBuilder: (context, index) {
                    final item = connections[index];
                    if (item == null) return const SizedBox.shrink();
                    final metadata = item.metadata;
                    final destination = metadata?.host?.isNotEmpty == true
                        ? metadata!.host!
                        : metadata?.destinationIP ?? 'Unknown destination';
                    final chain = item.chains?.isNotEmpty == true
                        ? item.chains!.first.toString()
                        : 'Direct';

                    return Padding(
                      padding: .symmetric(horizontal: 12.w, vertical: 5.h),
                      child: InkButton(
                        backgroundColor: const Color.fromARGB(
                          255,
                          226,
                          226,
                          226,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        borderRadius: BorderRadius.circular(6),
                        overlayColor: const Color(0x2EA1A0A0),
                        onPressed: () => _showConnectionDetails(context, item),
                        child: Row(
                          children: [
                            const Icon(Icons.public, size: 20),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    destination,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 15),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    '${metadata?.network ?? '未知网络'} · $chain · ↓${_formatBytes(item.download)}  ↑${_formatBytes(item.upload)}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.grey.shade700,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const Icon(Icons.chevron_right, size: 20),
                          ],
                        ),
                      ),
                    );
                  },
                );

                return Refresh(
                  scrollController: controller,
                  isEmpty: connections.isEmpty,
                  emptyWidget: Center(
                    child: Text(
                      'Empty',
                      style: .new(
                        color: Color(0xFF333333),
                        fontSize: 15.sp,
                        fontWeight: .w500,
                      ),
                    ),
                  ),
                  slivers: [
                    body,
                    if (connections.isNotEmpty)
                      SliverToBoxAdapter(child: bottom.verticalSpace),
                  ],
                );
              }).ns,
            ),
          ],
        ),
      ),
    );
  }

  void _showConnectionDetails(
    BuildContext context,
    ConnectionsConnections connection,
  ) {
    showCenterDialog<void>(
      context,
      alignment: .new(0, -0.3),
      BaseDialog(
        title: 'Connection details',
        center: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 360),
          child: Container(
            padding: .symmetric(horizontal: 32.w),
            alignment: .centerLeft,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                12.verticalSpace,
                Expanded(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _detail('Host', connection.metadata?.host),
                        _detail('Network', connection.metadata?.network),
                        _detail('Type', connection.metadata?.type),
                        _detail(
                          'Source',
                          _endpoint(
                            connection.metadata?.sourceIP,
                            connection.metadata?.sourcePort,
                          ),
                        ),
                        _detail(
                          'Destination',
                          _endpoint(
                            connection.metadata?.destinationIP,
                            connection.metadata?.destinationPort,
                          ),
                        ),
                        _detail('DNS mode', connection.metadata?.dnsMode),
                        _detail('Proxy chain', connection.chains?.join(' → ')),
                        _detail('Rule', connection.rule),
                        _detail('Rule payload', connection.rulePayload),
                        _detail('Started', _formatStarted(connection.start)),
                        _detail(
                          'Downloaded',
                          _formatBytes(connection.download),
                        ),
                        _detail('Uploaded', _formatBytes(connection.upload)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        leftLabel: 'Cancel',
        rightLabel: 'Close connection',
        leftVoidCallback: () => Navigator.of(context).pop(),
        rightVoidCallback: connection.id == null
            ? null
            : () async {
                try {
                  await clashConnectionsNotifier.closeConnection(
                    connection.id!,
                  );
                  if (context.mounted) Navigator.of(context).pop();
                } catch (_) {
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Could not close connection.'),
                    ),
                  );
                }
              },
      ),
    );
  }

  Widget _detail(String label, String? value) {
    if (value == null || value.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text('$label: $value'),
    );
  }

  String _endpoint(String? address, String? port) {
    if (address == null || address.isEmpty) return '';
    return port == null || port.isEmpty ? address : '$address:$port';
  }

  String? _formatStarted(String? value) {
    if (value == null || value.isEmpty) return value;
    final date = DateTime.tryParse(value)?.toLocal();
    if (date == null) return value;
    return formatDateYMdHms(date);
  }

  String _formatBytes(int? bytes) {
    final value = bytes ?? 0;
    if (value >= 1024 * 1024) {
      return '${(value / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (value >= 1024) {
      return '${(value / 1024).toStringAsFixed(1)} KB';
    }
    return '$value B';
  }
}
