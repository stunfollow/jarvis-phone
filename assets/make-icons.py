#!/usr/bin/env python3
# 生成 JARVIS 手机版的扁平 SVG 图标（单色 fill，ArkUI 用 fillColor 着色）。
# 输出到 src/entry/src/main/resources/base/media/。
import os

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   '..', 'src', 'entry', 'src', 'main', 'resources', 'base', 'media')

ICONS = {
    # 会话列表：三条横线
    'ic_menu': '<path d="M4 5.6h16a1.4 1.4 0 1 1 0 2.8H4a1.4 1.4 0 1 1 0-2.8zm0 5h16a1.4 1.4 0 1 1 0 2.8H4a1.4 1.4 0 1 1 0-2.8zm0 5h16a1.4 1.4 0 1 1 0 2.8H4a1.4 1.4 0 1 1 0-2.8z"/>',
    # 设置：滑杆
    'ic_settings': '<path d="M4 6h9v2H4zm13 0h3v2h-3zM4 16h3v2H4zm7 0h9v2h-9z"/><circle cx="15" cy="7" r="2.6"/><circle cx="9" cy="17" r="2.6"/>',
    # 历史
    'ic_history': '<path d="M13 3a9 9 0 0 0-9 9H1l3.9 3.9.1.1L9 12H6a7 7 0 1 1 2.05 4.95l-1.42 1.42A9 9 0 1 0 13 3zm-1 5v5l4.25 2.52.75-1.23-3.5-2.08V8z"/>',
    # 显示模式：上下两块
    'ic_layout': '<path d="M4 4.5h16a1.5 1.5 0 0 1 1.5 1.5v4a1.5 1.5 0 0 1-1.5 1.5H4A1.5 1.5 0 0 1 2.5 10V6A1.5 1.5 0 0 1 4 4.5zm0 9h16a1.5 1.5 0 0 1 1.5 1.5v3a1.5 1.5 0 0 1-1.5 1.5H4A1.5 1.5 0 0 1 2.5 18v-3A1.5 1.5 0 0 1 4 13.5z"/>',
    # 权限：盾
    'ic_shield': '<path d="M12 2 3.5 5.6v6.1c0 5.2 3.6 10 8.5 11.3 4.9-1.3 8.5-6.1 8.5-11.3V5.6L12 2zm-1.2 13.3-3.6-3.6 1.4-1.4 2.2 2.2 4.6-4.6 1.4 1.4z"/>',
    # 思考强度：闪电
    'ic_bolt': '<path d="M11.8 2 5 13.2h4.6L9.2 22 17 10.4h-4.8z"/>',
    # 麦克风
    'ic_mic': '<path d="M12 14.5a3.5 3.5 0 0 0 3.5-3.5V6a3.5 3.5 0 0 0-7 0v5a3.5 3.5 0 0 0 3.5 3.5zm6-3.5a6 6 0 0 1-5 5.9V21h-2v-4.1A6 6 0 0 1 6 11h2a4 4 0 0 0 8 0z"/>',
    # 停止
    'ic_stop': '<rect x="7" y="7" width="10" height="10" rx="2"/>',
    # 发送：上箭头
    'ic_send': '<path d="M12 3.2 19.4 11l-1.5 1.4-4.9-4.9V21h-2V7.5L6.1 12.4 4.6 11z"/>',
    # 附件：加号
    'ic_plus': '<path d="M11 4h2v7h7v2h-7v7h-2v-7H4v-2h7z"/>',
    # 关闭
    'ic_close': '<path d="M6.4 5 12 10.6 17.6 5 19 6.4 13.4 12 19 17.6 17.6 19 12 13.4 6.4 19 5 17.6 10.6 12 5 6.4z"/>',
    # 勾
    'ic_check': '<path d="M9.55 18 3.55 12l1.45-1.45 4.55 4.55L19 5.65 20.45 7.1z"/>',
    # 重命名：铅笔
    'ic_edit': '<path d="M3 17.25V21h3.75L17.8 9.95l-3.75-3.75L3 17.25zM20.7 7.04a1 1 0 0 0 0-1.41l-2.34-2.34a1 1 0 0 0-1.41 0l-1.83 1.83 3.75 3.75 1.83-1.83z"/>',
    # 删除
    'ic_trash': '<path d="M6 19a2 2 0 0 0 2 2h8a2 2 0 0 0 2-2V7H6v12zM19 4h-3.5l-1-1h-5l-1 1H5v2h14V4z"/>',
    # 压缩
    'ic_compress': '<path d="M8 3h2v4.2L13.6 3.6 15 5 11.4 8.6H15v2H8V3zm8 18h-2v-4.2L10.4 20.4 9 19l3.6-3.6H9v-2h7v8z"/>',
    # 展开箭头
    'ic_chevron': '<path d="M8.6 4.4 7.2 5.8 13.4 12l-6.2 6.2 1.4 1.4L17.6 12z"/>',
    # 返回
    'ic_back': '<path d="M15.4 5.6 14 4.2 5.8 12 14 19.8 15.4 18.4 8.6 12z"/>',
    # 工具调用
    'ic_tool': '<path d="M14.7 3a5.6 5.6 0 0 0-5.2 7.6L3 17.1V21h3.9l6.5-6.5A5.6 5.6 0 1 0 14.7 3zm0 2a3.6 3.6 0 1 1 0 7.2 3.6 3.6 0 0 1 0-7.2z"/>',
    # 新建对话
    'ic_newchat': '<path d="M4 4h10v2H6v12h12v-8h2v8a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2zm13.5-1.4L19.4 4 15 8.4V10h1.6z"/>',
    # 聊天气泡
    'ic_chat': '<path d="M4 3.5h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H8.8L4 21.2V17.5a2 2 0 0 1-2-2v-10a2 2 0 0 1 2-2zm3 6.2a1.3 1.3 0 1 0 0 2.6 1.3 1.3 0 0 0 0-2.6zm5 0a1.3 1.3 0 1 0 0 2.6 1.3 1.3 0 0 0 0-2.6zm5 0a1.3 1.3 0 1 0 0 2.6 1.3 1.3 0 0 0 0-2.6z"/>',
    # 斜杠命令：一个斜杠
    'ic_command': '<path d="M14.6 3h2.4L9.4 21H7z"/>',
}

TPL = ('<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" '
       'fill="#000000">{body}</svg>\n')

os.makedirs(OUT, exist_ok=True)
for name, body in ICONS.items():
    with open(os.path.join(OUT, name + '.svg'), 'w', encoding='utf-8') as f:
        f.write(TPL.format(body=body))
    print('wrote', name + '.svg')
