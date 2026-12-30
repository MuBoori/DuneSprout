"""Always run guarded reads; additionally qualify sanitizers where supported."""
import argparse,os,pathlib,shlex,subprocess,tempfile
parser=argparse.ArgumentParser()
parser.add_argument('--header',type=pathlib.Path,required=True)
parser.add_argument('--guard',type=pathlib.Path,required=True)
parser.add_argument('--require-neon',action='store_true')
parser.add_argument('--require-sanitizers',action='store_true')
args=parser.parse_args()
header=args.header.resolve();guard=args.guard.resolve()
compiler=shlex.split(os.environ.get('CC','cc'))
sanitizers=['-fsanitize=address,undefined','-fno-sanitize-recover=all']

def execute(command):
 result=subprocess.run(command,capture_output=True,text=True,timeout=120)
 if result.returncode:
  raise RuntimeError(f'Command failed ({result.returncode}): {command}\n{result.stdout}{result.stderr}')
 return result.stdout

with tempfile.TemporaryDirectory(prefix='framework-json-scan-') as directory:
 root=pathlib.Path(directory)
 def qualify(label,flags):
  for scalar in [False,True]:
   binary=root/(label+('-scalar' if scalar else '-native'))
   command=compiler+['-O2','-g','-Wall','-Wextra','-Werror',*flags]
   if scalar:command+=['-DFRAMEWORK_JSON_FORCE_SCALAR']
   execute(command+['-I',str(header.parent),str(guard),'-o',str(binary)])
   output=execute([str(binary)])
   # The compiled header reports the selected compiler-target backend.
   if not any('backend='+backend in output for backend in ['scalar','NEON']):
    raise RuntimeError('Missing compiled backend evidence: '+output)
   if scalar and 'backend=scalar' not in output:raise RuntimeError('Forced scalar backend was not selected')
   if not scalar and args.require_neon and 'backend=NEON' not in output:
    raise RuntimeError('NEON required, but the compiler selected the scalar backend')
   print(label+': '+output.strip(),flush=True)
 qualify('guard',[])
 probe=root/'probe.c';probe.write_text('int main(void){return 0;}\n')
 supported=subprocess.run(compiler+[*sanitizers,str(probe),'-o',str(root/'probe')],capture_output=True,text=True)
 if supported.returncode==0:
  supported=subprocess.run([str(root/'probe')],capture_output=True,text=True)
 if supported.returncode!=0:
  message='sanitizers unavailable: '+supported.stderr.strip()
  if args.require_sanitizers:raise RuntimeError(message)
  print('SKIP '+message,flush=True)
 else:
  qualify('asan-ubsan',sanitizers)
