#!/bin/zsh
cd "${0:A:h}"
/usr/bin/python3 Bridge/activate_shared_backend.py
printf '\n按回车关闭此窗口。'
read -r reply
