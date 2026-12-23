#!/bin/sh
if python3 -W ignore Tests/test_driver.py "DriverTest.$1" >"build/$1.log" 2>&1; then echo "ok   $1"
else echo "FAIL $1"; cat "build/$1.log"; exit 1; fi
