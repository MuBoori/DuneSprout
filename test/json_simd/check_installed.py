"""Stage framework-core alone and exercise native/bytecode and policy boundaries."""
import argparse,os,pathlib,subprocess,tempfile,shutil
parser=argparse.ArgumentParser()
parser.add_argument('--root',type=pathlib.Path,required=True)
parser.add_argument('--checker',type=pathlib.Path,required=True)
parser.add_argument('--profile',choices=['dev','release'],default='release')
args=parser.parse_args();root=args.root.resolve();checker=args.checker.resolve()

def run(command,cwd,env,diagnostic=None):
 result=subprocess.run([str(x) for x in command],cwd=cwd,env=env,capture_output=True,text=True,timeout=240)
 if diagnostic is None and result.returncode==0:return result.stdout
 if diagnostic and result.returncode!=0 and diagnostic in result.stderr:return result.stderr
 raise RuntimeError(f'{command}: {result.returncode}\n{result.stdout}\n{result.stderr}')

env=dict(os.environ)
for key in ['DUNE_BUILD_DIR','OCAMLPATH','CAML_LD_LIBRARY_PATH']:env.pop(key,None)
with tempfile.TemporaryDirectory(prefix='framework-json-install-') as temporary:
 base=pathlib.Path(temporary).resolve();prefix=base/'prefix';app=base/'consumer';app.mkdir()
 kit=base/'package';kit.mkdir()
 for name in ['dune','dune-project','framework-core.opam']:shutil.copyfile(root/name,kit/name)
 shutil.copytree(root/'lib/core',kit/'lib/core')
 run(['dune','build','--root',kit,'--profile',args.profile,'framework-core.install'],kit,env)
 run(['dune','install','--root',kit,'--profile',args.profile,'--prefix',prefix,'framework-core'],kit,env)
 env['OCAMLPATH']=str(prefix/'lib')
 stubs=[str(prefix/'lib/stublibs')]
 if env.get('OPAM_SWITCH_PREFIX'):stubs.append(str(pathlib.Path(env['OPAM_SWITCH_PREFIX'])/'lib/stublibs'))
 env['CAML_LD_LIBRARY_PATH']=os.pathsep.join(stubs)
 facade=pathlib.Path(run(['ocamlfind','query','framework-core'],app,env).strip()).resolve()
 if facade != prefix/'lib/framework-core':raise RuntimeError(f'Consumer resolved unexpected library {facade}; expected {prefix / "lib/framework-core"}')
 (app/'dune-project').write_text('(lang dune 3.20)\n(implicit_transitive_deps false)\n')
 (app/'dune').write_text('(executable (name consumer) (modules consumer) (modes native byte) (libraries framework-core) (flags (:standard -w +8+74 -warn-error +8+74)))\n')
 shutil.copyfile(pathlib.Path(__file__).with_name('installed_consumer.ml'),app/'consumer.ml')
 run(['dune','build','--root',app,'--profile',args.profile,'consumer.exe','consumer.bc'],app,env)
 for name in ['consumer.exe','consumer.bc']:
  binary=app/'_build/default'/name
  command=['ocamlrun',binary] if name.endswith('.bc') else [binary]
  print(run(command,app,env).strip())
 # Executable code prints results and is trusted test code, so compile a pure
 # ordinary consumer separately for the policy gate.
 ordinary=app/'ordinary.ml';ordinary.write_text('module J = Framework_core.Json_api\nlet encode r x = J.one r x\n')
 compile=['ocamlfind','ocamlc','-package','framework-core','-bin-annot','-w','+8+74','-warn-error','+8+74','-c']
 run([*compile,ordinary],app,env)
 run([checker,ordinary.with_suffix('.cmt')],app,env)
 for source in ['let _ = Framework_core.Json_api.Writer.native_scan\n',
                'module J = Framework_core__Json_api\nlet _ = J.Writer.native_scan\n']:
  ordinary.write_text(source)
  run([*compile,ordinary],app,env,diagnostic='Unbound module')
 ordinary.write_text('external scan : string -> int -> int = "framework_json_first_escape" [@@noalloc]\n')
 run([*compile,ordinary],app,env)
 run([checker,ordinary.with_suffix('.cmt')],app,env,diagnostic='external-declaration')
 print('Installed native/bytecode package, hidden writer and raw-primitive policy rejection passed.')
