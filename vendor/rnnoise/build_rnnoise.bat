@echo off
setlocal
rem Builds rnnoise.lib with MSVC (x64 Native Tools prompt). AVX2+FMA: voz checks the CPU at startup.
pushd "%~dp0" || exit /b 1
cl -nologo -MT -TC -O2 -fp:fast -arch:AVX2 -D__FMA__ -DHAVE_CONFIG_H -Iinclude -Isrc -c ^
  src\denoise.c src\rnn.c src\pitch.c src\kiss_fft.c src\celt_lpc.c src\nnet.c ^
  src\nnet_default.c src\parse_lpcnet_weights.c src\rnnoise_data.c src\rnnoise_tables.c
if errorlevel 1 ( popd & exit /b 1 )
lib -nologo -OUT:rnnoise.lib denoise.obj rnn.obj pitch.obj kiss_fft.obj celt_lpc.obj nnet.obj ^
  nnet_default.obj parse_lpcnet_weights.obj rnnoise_data.obj rnnoise_tables.obj
set err=%errorlevel%
del *.obj
popd
exit /b %err%
