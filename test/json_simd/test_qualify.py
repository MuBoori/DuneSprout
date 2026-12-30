"""Regression tests for the native qualification runner's failure behavior."""
import os,pathlib,shlex,subprocess,sys,tempfile,unittest
HERE=pathlib.Path(__file__).resolve().parent
HEADER=pathlib.Path(sys.argv.pop(1)).resolve()
class QualificationTests(unittest.TestCase):
 def invoke(self,guard,env=None,extra=()):
  return subprocess.run([sys.executable,str(HERE/'qualify.py'),'--header',str(HEADER),'--guard',str(guard),*extra],env=env,capture_output=True,text=True)
 def test_undefined_behavior_is_fatal(self):
  with tempfile.TemporaryDirectory(prefix='json-ubsan-') as directory:
   guard=pathlib.Path(directory)/'bad.c'
   guard.write_text('#include <limits.h>\n#include <stdio.h>\n#include "json_scan.h"\nint main(void){volatile int x=INT_MAX;volatile int y=x+1;(void)y;printf("backend=%s\\n",FRAMEWORK_JSON_SCAN_NEON?"NEON":"scalar");return 0;}\n')
   result=self.invoke(guard)
   if 'SKIP sanitizers unavailable' in result.stdout:self.skipTest('sanitizers unavailable on this compiler')
   self.assertNotEqual(result.returncode,0,'UBSan violation was silently accepted')
   self.assertIn('runtime error',result.stdout+result.stderr)
 def test_forced_scalar_compiler_is_supported(self):
  env=dict(os.environ,CC=os.environ.get('CC','cc')+' -DFRAMEWORK_JSON_FORCE_SCALAR')
  result=self.invoke(HERE/'guard.c',env)
  self.assertEqual(result.returncode,0,result.stdout+result.stderr)
  strict=self.invoke(HERE/'guard.c',env,('--require-neon',))
  self.assertNotEqual(strict.returncode,0)
  self.assertIn('NEON required',strict.stderr)
 def test_missing_sanitizers_does_not_skip_plain_guard(self):
  with tempfile.TemporaryDirectory(prefix='json-no-sanitizer-') as directory:
   compiler=pathlib.Path(directory)/'compiler'
   compiler.write_text('#!'+sys.executable+'\nimport os,sys\nif any(x.startswith("-fsanitize=") for x in sys.argv[1:]):\n print("test toolchain has no sanitizer runtime",file=sys.stderr);sys.exit(1)\nos.execvp("cc",["cc",*sys.argv[1:]])\n')
   compiler.chmod(0o700)
   result=self.invoke(HERE/'guard.c',dict(os.environ,CC=shlex.quote(str(compiler))))
   self.assertEqual(result.returncode,0,result.stdout+result.stderr)
   self.assertIn('Guard-page',result.stdout)
   self.assertIn('sanitizers unavailable',result.stdout)
   strict=self.invoke(HERE/'guard.c',dict(os.environ,CC=shlex.quote(str(compiler))),('--require-sanitizers',))
   self.assertNotEqual(strict.returncode,0)
   self.assertIn('sanitizers unavailable',strict.stderr)
if __name__=='__main__':unittest.main()
