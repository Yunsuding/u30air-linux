part of 'esim_page.dart';

class _EditProfileDialog extends StatefulWidget {
  const _EditProfileDialog({
    required this.title,
    required this.initialNickname,
    required this.initialPhone,
  });

  final String title;
  final String initialNickname;
  final String initialPhone;

  @override
  State<_EditProfileDialog> createState() => _EditProfileDialogState();
}

class _EditProfileDialogState extends State<_EditProfileDialog> {
  late final TextEditingController _nickCtrl;
  late final TextEditingController _phoneCtrl;

  @override
  void initState() {
    super.initState();
    _nickCtrl = TextEditingController(text: widget.initialNickname);
    _phoneCtrl = TextEditingController(text: widget.initialPhone);
  }

  @override
  void dispose() {
    _nickCtrl.dispose();
    _phoneCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _nickCtrl,
            decoration: const InputDecoration(
              labelText: '备注名称（同步写入芯片）',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _phoneCtrl,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(
              labelText: '关联手机号',
              hintText: '例如 +447700900123',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            (nickname: _nickCtrl.text, phone: _phoneCtrl.text),
          ),
          child: const Text('保存'),
        ),
      ],
    );
  }
}
