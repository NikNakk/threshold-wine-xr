# Copyright 2026 Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
ROOT=Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT/'tools'))
import managed_profiles as profiles
import prepare_notproton as notproton

def records(text):
    """A minimal reader of the descriptor grammar, for checking our own output."""
    result={};current=None
    for line in text.splitlines():
        line=line.strip()
        if not line or line.startswith('#'):continue
        if line.startswith('['):current=line[1:-1].strip();result[current]=[];continue
        name,value=line.split('=',1);result[current].append((name.strip(),value.strip()))
    return result

def values(record,name):
    return [v for n,v in record if n==name]

class NotProton(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(prefix='notproton profile ');self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name).resolve();self.bridge=self.root/'bridge'
        def write(base,name,data=b'fixture'):
            path=base/name;path.parent.mkdir(parents=True,exist_ok=True);path.write_bytes(data);return path
        self.write=write
        builtin=b'MZ'+b'\0'*62+b'Wine builtin DLL'
        self.builtin=builtin
        for name in ['x86_64-unix/wineopenxr.so','lib/libopenxr_loader.dylib']:write(self.bridge,name)
        write(self.bridge,'x86_64-windows/wineopenxr.dll',builtin)
        self.loader=write(self.root,'openxr_loader.dll')
        artifacts={key:str(self.root/key) for key in ['monado/macos-x86_64','xrizer/windows-x86_64','dxmt/macos-x86_64','dxmt/windows-x86_64']}
        write(Path(artifacts['monado/macos-x86_64']),'share/openxr/1/openxr_monado.json',b'{"runtime":{"library_path":"x"}}')
        write(Path(artifacts['xrizer/windows-x86_64']),'bin/vrclient_x64.dll')
        write(Path(artifacts['dxmt/macos-x86_64']),'x86_64-unix/winemetal.so')
        for name in notproton.DXMT_DLLS:write(Path(artifacts['dxmt/windows-x86_64']),'x86_64-windows/'+name,builtin)
        self.artifacts=artifacts
        self.stack=write(self.root,'stack.json',json.dumps({'schema':profiles.SCHEMA,'id':'np-test','artifacts':artifacts}).encode())
        self.output=self.root/'Application Support/notproton-xr'

    def prepare(self,**options):
        return notproton.prepare(self.stack,self.bridge,self.loader,self.output,**options)

    def prepare_again(self,**options):
        return notproton.prepare(self.stack,self.bridge,self.loader,self.output.with_name('again'),**options)

    def test_variants_lay_bridge_and_dxmt_over_the_runner_for_one_build(self):
        out=self.prepare()
        for name in ['variants/bridge/x86_64-unix/wineopenxr.so','variants/bridge/x86_64-unix/libopenxr_loader.dylib',
                     'variants/bridge/x86_64-windows/wineopenxr.dll','variants/dxmt/x86_64-unix/winemetal.so',
                     *['variants/dxmt/x86_64-windows/'+n for n in notproton.DXMT_DLLS],
                     'stage/openxr_loader.dll','openvr/bin/vrclient_x64.dll']:
            self.assertTrue((out/name).is_file(),name)
        found=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())
        self.assertEqual(set(found),{notproton.BRIDGE_VARIANT,notproton.DXMT_VARIANT})
        bridge=found[notproton.BRIDGE_VARIANT]
        self.assertEqual(values(bridge,'src'),[str(out/'variants/bridge')])
        self.assertEqual(values(bridge,'dst'),['lib/wine'])
        self.assertEqual(values(found[notproton.DXMT_VARIANT],'dst'),['lib/dxmt'])
        for record in found.values():self.assertEqual(values(record,'build'),[notproton.DEFAULT_BUILD])

    def test_dxmt_i386_is_ours_or_removed_never_crossovers(self):
        out=self.prepare()
        record=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())[notproton.DXMT_VARIANT]
        self.assertEqual(values(record,'remove'),['i386-windows/'+n for n in notproton.DXMT_DLLS])
        self.assertFalse((out/'variants/dxmt/i386-windows').exists())
        import shutil;shutil.rmtree(out)
        stack=json.loads(self.stack.read_text())
        stack['artifacts']['dxmt/windows-i386']=str(self.root/'dxmt/windows-i386')
        for name in notproton.DXMT_DLLS:self.write(self.root/'dxmt/windows-i386','i386-windows/'+name,self.builtin)
        self.stack.write_text(json.dumps(stack))
        out=self.prepare()
        record=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())[notproton.DXMT_VARIANT]
        self.assertEqual(values(record,'remove'),[])
        for name in notproton.DXMT_DLLS:self.assertTrue((out/'variants/dxmt/i386-windows'/name).is_file())

    def add_win32(self):
        for name in notproton.DXMT_DLLS:
            self.write(Path(self.artifacts['dxmt/windows-x86_64']),'i386-windows/'+name,self.builtin)
        self.write(self.bridge,'i386-windows/wineopenxr.dll',self.builtin)
        self.write(self.bridge,'i386-windows/openxr_loader.dll',b'loader32')
        self.write(Path(self.artifacts['xrizer/windows-x86_64']),'bin/vrclient.dll')

    def test_win32_prelaunch_registers_both_views_once_in_a_fresh_prefix(self):
        self.add_win32()
        out=self.prepare()
        info=json.loads((out/'threshold-notproton.json').read_text())
        self.assertTrue(info['xrizer_win32'])
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN]
        hook,=values(row,'prelaunch')
        self.assertIn(str(Path(hook).relative_to(out)),info['file_hashes'])
        # The loader sits in a runner tree, as CrossOver's does, beside its builtin DLLs.
        wine=self.root/'runner/lib/wine'
        self.write(wine,'i386-windows/wineopenxr.dll',self.builtin)
        loader=self.write(wine,'aarch64-unix/test wine',br"""#!/bin/sh
set -eu
cd "$WINEPREFIX"
case "$2" in
    query) printf '    ActiveRuntime    REG_SZ    %s\r\n' "$(cat "view${6##*:}")" ;;
    add) printf '%s' "$9" >"view${10##*:}"; echo "$9" >>writes ;;
    *) exit 1 ;;
esac
""")
        loader.chmod(0o755)
        prefix=self.root/'game prefix'
        wow=prefix/'drive_c/windows/syswow64'
        # A prefix not yet updated keeps an older copy; the runner's is what Wine loads.
        self.write(wow,'wineopenxr.dll',b'older bridge')
        self.write(prefix,'drive_c/windows/system32/wineopenxr64.json')
        env=dict(os.environ,WINELOADER=str(loader),WINEPREFIX=str(prefix))
        for _ in range(2):
            subprocess.run([hook,'prelaunch'],env=env,check=True)
        self.assertEqual((prefix/'view64').read_text(),r'C:\windows\system32\wineopenxr64.json')
        self.assertEqual((prefix/'view32').read_text(),r'C:\wineopenxr32.json')
        self.assertEqual(len((prefix/'writes').read_text().splitlines()),2)
        self.assertEqual((wow/'openxr_loader.dll').read_bytes(),b'loader32')
        self.assertEqual(json.loads((prefix/'drive_c/wineopenxr32.json').read_text())['runtime']['library_path'],'wineopenxr.dll')
        self.write(wine,'i386-windows/wineopenxr.dll',b'other bridge')
        stale=subprocess.run([hook,'prelaunch'],env=env,capture_output=True)
        self.assertNotEqual(stale.returncode,0)
        self.assertIn(b'stale',stale.stderr)
        self.write(wine,'i386-windows/wineopenxr.dll',self.builtin)
        self.write(wow,'openxr_loader.dll',b'foreign')
        result=subprocess.run([hook,'prelaunch'],env=env,capture_output=True)
        self.assertNotEqual(result.returncode,0)
        self.assertEqual((wow/'openxr_loader.dll').read_bytes(),b'foreign')

    def test_legacy_stack_has_no_registration_hook(self):
        out=self.prepare()
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN]
        self.assertFalse(values(row,'prelaunch'))
        self.assertFalse((out/'notproton/win32').exists())

    def test_plugin_points_both_loaders_at_the_right_runtime(self):
        out=self.prepare(tools=['notproton-26.3','notproton-fex-rosetta*'])
        found=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())
        main=found[notproton.PLUGIN]
        env=dict(v.split('=',1) for v in values(main,'env'))
        self.assertEqual(env['XR_RUNTIME_JSON'],'C:\\windows\\system32\\'+notproton.MANIFEST_NAME)
        self.assertEqual(env['MWXR_LOG_FILE'],'wineopenxr.log')
        self.assertEqual(env['MWXR_NATIVE_RUNTIME_JSON'],str(Path(self.artifacts['monado/macos-x86_64'])/'share/openxr/1/openxr_monado.json'))
        self.assertEqual(values(main,'stage'),[str(out/'stage')])
        manifest=json.loads((out/'stage'/notproton.MANIFEST_NAME).read_text())
        self.assertEqual(manifest['runtime']['library_path'],'C:\\windows\\system32\\wineopenxr.dll')
        openvr=found[notproton.PLUGIN+'_OPENVR']
        self.assertEqual(values(openvr,'depends'),[notproton.PLUGIN])
        self.assertEqual(values(openvr,'env')[0],'VR_OVERRIDE=Z:'+str(out/'openvr').replace('/','\\'))
        for record in found.values():
            self.assertEqual(values(record,'tools'),['notproton-26.3','notproton-fex-rosetta*'])
        inventory=json.loads((out/'threshold-notproton.json').read_text())
        self.assertIn('stage/openxr_loader.dll',inventory['file_hashes'])

    def test_foveation_rows_follow_the_dxmt_build(self):
        out=self.prepare()
        found=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())
        self.assertNotIn(notproton.PLUGIN+'_FOVEATION',found)
        self.assertFalse(json.loads((out/'threshold-notproton.json').read_text())['dxmt_foveation'])
        self.write(Path(self.artifacts['dxmt/macos-x86_64']),'x86_64-unix/winemetal.so',b'..DXMT_STAY_WARPED..')
        out=notproton.prepare(self.stack,self.bridge,self.loader,self.root/'fov')
        found=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())
        row=found[notproton.PLUGIN+'_FOVEATION']
        env=dict(v.split('=',1) for v in values(row,'env'))
        self.assertEqual(values(row,'depends'),[notproton.PLUGIN])
        # The provider refuses to start without all three DXMT settings, and reads the
        # profile from MWXR_GAZE_FOVEATION, where a bare 1 would mean full rate.
        self.assertEqual((env['MWXR_FOVEATION_PROVIDER'],env['DXMT_STAY_WARPED'],env['DXMT_RATE_MAP_POSITION'],
                          env['DXMT_RATE_MAP_READ']),('monado-angular','external','1','1'))
        self.assertEqual(env['MWXR_GAZE_FOVEATION'],'0.3,12,27')
        self.assertEqual((env['KK_IMPLICIT_FDM'],env['MESA_KK_EXPERIMENTAL']),('auto','fdm_rate'))
        self.assertEqual(env['TF_PROCESS_PROFILE_SHARE'],'threshold-xr')
        self.assertEqual(values(found['NOTPROTON_ENV_KK_IMPLICIT_SINGLE'],'depends'),[notproton.PLUGIN+'_FOVEATION'])
        strength=found['NOTPROTON_ENV_MWXR_GAZE_FOVEATION_PROFILE']
        self.assertEqual([c.split('=')[0].strip() for c in values(strength,'choice')],['0.25,10,22','0.25,7,18'])
        for sub in ('NOTPROTON_ENV_MWXR_GAZE_FOVEATION_FIXED','NOTPROTON_ENV_MWXR_GAZE_FOVEATION_PROFILE',
                    'NOTPROTON_ENV_MWXR_ANGULAR_PROFILE'):
            self.assertEqual(values(found[sub],'depends'),[notproton.PLUGIN+'_FOVEATION'])
        self.assertTrue(json.loads((out/'threshold-notproton.json').read_text())['dxmt_foveation'])

    def test_xrizer_logs_inside_the_prefix(self):
        out=self.prepare()
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN+'_OPENVR']
        env=dict(v.split('=',1) for v in values(row,'env'))
        self.assertEqual(env['XRIZER_STATE_HOME'],'C:\\ProgramData')
        self.assertEqual(env['RUST_LOG'],'xrizer=info')

    def test_old_openvr_loaders_get_all_three_paths(self):
        # An old openvr_api.dll ignores VR_OVERRIDE unless the config and log paths come too.
        out=self.prepare()
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN+'_OPENVR']
        env=dict(v.split('=',1) for v in values(row,'env'))
        self.assertEqual(env['VR_CONFIG_PATH'],'C:\\ProgramData\\xrizer')
        self.assertEqual(env['VR_LOG_PATH'],'C:\\ProgramData\\xrizer')
        self.assertIn('VR_OVERRIDE',env)

    def test_vulkan_variant_and_kosmickrisp_come_together(self):
        wine=self.root/'vulkan-wine'
        for name in notproton.VULKAN_WINE_FILES:
            self.write(wine,name,self.builtin if name.endswith('.dll') else b'fixture')
        kk=self.root/'kk'
        driver=self.write(self.root/'kk-build','libvulkan_kosmickrisp.dylib')
        self.write(kk,'lib/libvulkan.1.dylib')
        self.write(kk,'icd/'+notproton.KK_ICD,json.dumps({'file_format_version':'1.0.1',
            'ICD':{'library_path':str(driver),'api_version':'1.4.363'}}).encode())
        with self.assertRaises(ValueError):self.prepare(vulkan_wine=wine)
        out=self.prepare(vulkan_wine=wine,kosmickrisp=kk)
        for name in notproton.VULKAN_WINE_FILES:self.assertTrue((out/'variants/vulkan'/name).is_file(),name)
        variant=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())[notproton.VULKAN_VARIANT]
        self.assertEqual((values(variant,'dst'),values(variant,'build')),(['lib/wine'],[notproton.DEFAULT_BUILD]))
        # The driver travels with the composition and the manifest names it relatively.
        icd=json.loads((out/'kosmickrisp/icd'/notproton.KK_ICD).read_text())
        self.assertEqual(icd['ICD']['library_path'],'../lib/libvulkan_kosmickrisp.dylib')
        self.assertTrue((out/'kosmickrisp/lib/libvulkan_kosmickrisp.dylib').is_file())
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN+'_VULKAN']
        env=dict(v.split('=',1) for v in values(row,'env'))
        self.assertEqual(env['MWXR_LIBVULKAN'],str(out/'kosmickrisp/lib/libvulkan.1.dylib'))
        self.assertEqual(env['VK_DRIVER_FILES'],str(out/'kosmickrisp/icd'/notproton.KK_ICD))
        self.assertEqual(values(row,'depends'),[notproton.PLUGIN])

    def add_kosmickrisp(self):
        kk=self.root/'kk'
        driver=self.write(self.root/'kk-build','libvulkan_kosmickrisp.dylib')
        self.write(kk,'lib/libvulkan.1.dylib',b'x86_64 loader')
        self.write(kk,'icd/'+notproton.KK_ICD,json.dumps({'ICD':{'library_path':str(driver)}}).encode())
        return kk

    def test_vulkan_layer_needs_no_wine_build(self):
        kk=self.add_kosmickrisp()
        # A bridge without the layer still needs the Vulkan Wine build.
        with self.assertRaisesRegex(ValueError,'Vulkan Wine'):self.prepare(kosmickrisp=kk)
        for name in notproton.LAYER_FILES:self.write(self.bridge,'x86_64-unix/'+name)
        zink=self.root/'zink'
        for name in notproton.ZINK_DLLS:self.write(zink,name)
        # A Zink without the layer's private-data export needs the Vulkan Wine build.
        with self.assertRaisesRegex(ValueError,'Zink cannot export'):self.prepare(kosmickrisp=kk,zink=zink)
        self.write(zink,'libgallium_wgl.dll',b'zink '+notproton.ZINK_LAYER_EXPORT+b' export')
        out=notproton.prepare(self.stack,self.bridge,self.loader,self.output.with_name('zink'),kosmickrisp=kk,zink=zink)
        self.assertIn(notproton.PLUGIN+'_OPENGL',records((out/'notproton/plugins'/notproton.CONF_NAME).read_text()))
        self.assertTrue((out/'opengl/libgallium_wgl.dll').is_file())
        out=self.prepare(kosmickrisp=kk)
        # The loader becomes the runner's libMoltenVK.dylib; no Wine module is replaced.
        variants=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())
        self.assertNotIn(notproton.VULKAN_VARIANT,variants)
        variant=variants[notproton.VULKAN_LAYER_VARIANT]
        self.assertEqual((values(variant,'dst'),values(variant,'build')),(['lib/wine'],[notproton.DEFAULT_BUILD]))
        files=sorted(str(p.relative_to(out/'variants/vulkan-layer')) for p in (out/'variants/vulkan-layer').rglob('*') if p.is_file())
        self.assertEqual(files,['x86_64-unix/libMoltenVK.dylib'])
        self.assertEqual((out/'variants/vulkan-layer/x86_64-unix/libMoltenVK.dylib').read_bytes(),b'x86_64 loader')
        for name in notproton.LAYER_FILES:self.assertTrue((out/'vulkan-layer'/name).is_file(),name)
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN+'_VULKAN']
        env=dict(v.split('=',1) for v in values(row,'env'))
        self.assertNotIn('MWXR_LIBVULKAN',env)
        self.assertEqual(env['VK_DRIVER_FILES'],str(out/'kosmickrisp/icd'/notproton.KK_ICD))
        self.assertEqual((env['VK_ADD_LAYER_PATH'],env['VK_INSTANCE_LAYERS']),(str(out/'vulkan-layer'),notproton.LAYER_NAME))
        self.assertIn('unmodified Wine',values(row,'description')[0])
        manifest=json.loads((out/'threshold-notproton.json').read_text())
        self.assertEqual((manifest['vulkan'],manifest['vulkan_wine'],manifest['vulkan_layer']),(True,False,True))
        # With the Vulkan Wine build too, both variants exist and the row keeps MWXR_LIBVULKAN.
        wine=self.root/'vulkan-wine'
        for name in notproton.VULKAN_WINE_FILES:self.write(wine,name,self.builtin if name.endswith('.dll') else b'fixture')
        out=self.prepare_again(kosmickrisp=kk,vulkan_wine=wine,zink=zink)
        variants=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())
        self.assertIn(notproton.VULKAN_VARIANT,variants);self.assertIn(notproton.VULKAN_LAYER_VARIANT,variants)
        env=dict(v.split('=',1) for v in values(records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN+'_VULKAN'],'env'))
        self.assertIn('MWXR_LIBVULKAN',env);self.assertIn('VK_INSTANCE_LAYERS',env)

    @unittest.skipUnless(sys.platform=='darwin','needs clang and otool')
    def test_kosmickrisp_libraries_beside_the_driver_travel_with_it(self):
        build=self.root/'kk-build';build.mkdir()
        helper=build/'1234-libthreshold_foveation.0.6.0.dylib'
        subprocess.run(['clang','-dynamiclib','-x','c','-','-o',str(helper),'-Wl,-install_name,@loader_path/'+helper.name],
                       input=b'int g(void){return 0;}',check=True)
        driver=build/'libvulkan_kosmickrisp.dylib'
        subprocess.run(['clang','-dynamiclib','-x','c','-','-x','none','-o',str(driver),str(helper)],
                       input=b'int g(void); int f(void){return g();}',check=True)
        kk=self.root/'kk'
        self.write(kk,'lib/libvulkan.1.dylib')
        self.write(kk,'icd/'+notproton.KK_ICD,json.dumps({'ICD':{'library_path':str(driver)}}).encode())
        for name in notproton.LAYER_FILES:self.write(self.bridge,'x86_64-unix/'+name)
        out=self.prepare(kosmickrisp=kk)
        self.assertTrue((out/'kosmickrisp/lib'/helper.name).is_file())

    @unittest.skipUnless(sys.platform=='darwin','needs clang and lipo')
    def test_fex_tools_get_vulkan_through_the_layer_with_arm64_kosmickrisp(self):
        def dylib(path,arch):
            path.parent.mkdir(parents=True,exist_ok=True)
            subprocess.run(['clang','-arch',arch,'-dynamiclib','-x','c','-','-o',str(path)],input=b'int f(void){return 0;}',check=True)
            return path
        self.add_fex()
        kk=self.add_kosmickrisp()
        dylib(self.bridge/'x86_64-unix'/notproton.LAYER_FILES[0],'x86_64')
        dylib(self.bridge/'aarch64-unix'/notproton.LAYER_FILES[0],'arm64')
        self.write(self.bridge,'x86_64-unix/'+notproton.LAYER_FILES[1])
        package=self.root/'kk-arm64'
        for name in ('libvulkan_kosmickrisp.dylib','libSPIRV-Tools.dylib'):self.write(package,'lib/'+name)
        self.write(package,'lib/libvulkan.1.dylib',b'arm64 loader')
        self.write(package,'share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json',
                   json.dumps({'ICD':{'library_path':'../../../lib/libvulkan_kosmickrisp.dylib','api_version':'1.4.368'}}).encode())
        with self.assertRaisesRegex(ValueError,'FEX'):self.prepare(kosmickrisp=kk,kosmickrisp_arm64=package)
        out=self.prepare(fex=True,kosmickrisp=kk,kosmickrisp_arm64=package)
        layer=out/'vulkan-layer'/notproton.LAYER_FILES[0]
        self.assertEqual(set(subprocess.check_output(['lipo','-archs',str(layer)],text=True).split()),{'x86_64','arm64'})
        self.assertEqual((out/'variants/vulkan-layer/aarch64-unix/libMoltenVK.dylib').read_bytes(),b'arm64 loader')
        icd=json.loads((out/'kosmickrisp-arm64/icd'/notproton.KK_ICD_ARM64).read_text())
        self.assertEqual(icd['ICD']['library_path'],'../lib/libvulkan_kosmickrisp.dylib')
        self.assertTrue((out/'kosmickrisp-arm64/lib/libSPIRV-Tools.dylib').is_file())
        variants=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())
        self.assertEqual(values(variants[notproton.VULKAN_LAYER_VARIANT],'build'),[notproton.DEFAULT_BUILD,notproton.DEFAULT_FEX_BUILD])
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN+'_VULKAN']
        self.assertEqual(values(row,'tools'),['notproton-26.3',*notproton.DEFAULT_FEX_TOOLS])
        env=dict(v.split('=',1) for v in values(row,'env'))
        self.assertEqual(env['VK_DRIVER_FILES'].split(':'),[str(out/'kosmickrisp/icd'/notproton.KK_ICD),
                                                            str(out/'kosmickrisp-arm64/icd'/notproton.KK_ICD_ARM64)])

    def test_opengl_row_stages_zink_under_the_vulkan_row(self):
        wine=self.root/'vulkan-wine'
        for name in notproton.VULKAN_WINE_FILES:
            self.write(wine,name,self.builtin if name.endswith('.dll') else b'fixture')
        kk=self.root/'kk'
        driver=self.write(self.root/'kk-build','libvulkan_kosmickrisp.dylib')
        self.write(kk,'lib/libvulkan.1.dylib')
        self.write(kk,'icd/'+notproton.KK_ICD,json.dumps({'ICD':{'library_path':str(driver)}}).encode())
        zink=self.root/'zink'
        for name in notproton.ZINK_DLLS:self.write(zink,name)
        with self.assertRaises(ValueError):self.prepare(zink=zink)
        out=self.prepare(vulkan_wine=wine,kosmickrisp=kk,zink=zink)
        for name in notproton.ZINK_DLLS:self.assertTrue((out/'opengl'/name).is_file(),name)
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN+'_OPENGL']
        self.assertEqual(values(row,'depends'),[notproton.PLUGIN+'_VULKAN'])
        self.assertEqual(values(row,'stage'),[str(out/'opengl')])
        self.assertEqual(values(row,'overrides'),['opengl32=n,b'])
        env=dict(v.split('=',1) for v in values(row,'env'))
        self.assertEqual((env['GALLIUM_DRIVER'],env['KK_IMPLICIT_RUNTIME_FLIP']),('zink','1'))
        self.assertEqual(env['MESA_GL_VERSION_OVERRIDE'],'3.2COMPAT')
        self.assertEqual(env['MESA_KK_EXPERIMENTAL'],'custom_border,fdm_rate')
        # Rows later in the file win a variable they share, and this one must follow foveation.
        names=list(records((out/'notproton/plugins'/notproton.CONF_NAME).read_text()))
        if notproton.PLUGIN+'_FOVEATION' in names:
            self.assertLess(names.index(notproton.PLUGIN+'_FOVEATION'),names.index(notproton.PLUGIN+'_OPENGL'))

    def test_uevr_row_starts_the_injector_as_a_companion(self):
        injector=self.root/'uevr-build'
        for name in notproton.UEVR_FILES:self.write(injector,name)
        uevr=self.root/'uevr current'
        with self.assertRaises(ValueError):self.prepare(uevr_injector=injector,uevr_dir=uevr)
        self.write(uevr,'UEVRBackend.dll')
        with self.assertRaises(ValueError):self.prepare(uevr_injector=injector)
        out=self.prepare(uevr_injector=injector,uevr_dir=uevr)
        for name in notproton.UEVR_FILES:self.assertTrue((out/'uevr'/name).is_file(),name)
        rows=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())
        row=rows[notproton.PLUGIN+'_UEVR']
        exe=out/'uevr'/notproton.UEVR_FILES[0]
        # The output folder has a space in it, so the path is quoted.
        self.assertEqual(values(row,'companion'),[f'"{exe}"'])
        self.assertEqual(values(row,'requires'),[str(exe)])
        self.assertEqual(values(row,'env'),['MWXR_UEVR_DIR='+str(uevr),
                                            'MWXR_UEVR_PROFILES='+str(Path.home()/'Windows/uevr/profiles')])
        self.assertEqual(values(rows['NOTPROTON_ENV_MWXR_UEVR_RUNTIME'],'depends'),[notproton.PLUGIN+'_UEVR'])
        shared=self.root/'shared profiles'
        out=self.prepare_again(uevr_injector=injector,uevr_dir=uevr,uevr_profiles=shared)
        row=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN+'_UEVR']
        self.assertIn('MWXR_UEVR_PROFILES='+str(shared),values(row,'env'))
        plain=records((notproton.prepare(self.stack,self.bridge,self.loader,self.output.with_name('plain'))
                       /'notproton/plugins'/notproton.CONF_NAME).read_text())
        self.assertNotIn(notproton.PLUGIN+'_UEVR',plain)

    def add_fex(self,arm64ec=False,winemetal=b'fixture'):
        self.write(self.bridge,'aarch64-unix/wineopenxr.so')
        self.write(self.bridge,'lib/aarch64/libopenxr_loader.dylib',b'arm64 loader')
        stack=json.loads(self.stack.read_text())
        for key in ['monado/macos-arm64','dxmt/macos-arm64']:stack['artifacts'][key]=str(self.root/key)
        self.write(self.root/'monado/macos-arm64','share/openxr/1/openxr_monado.json',b'{"runtime":{"library_path":"y"}}')
        self.write(self.root/'dxmt/macos-arm64','aarch64-unix/winemetal.so',winemetal)
        if arm64ec:
            stack['artifacts']['dxmt/windows-arm64ec']=str(self.root/'dxmt/windows-arm64ec')
            for name in notproton.DXMT_DLLS:
                self.write(self.root/'dxmt/windows-arm64ec','aarch64-windows/'+name,self.builtin+b'arm64x')
        self.stack.write_text(json.dumps(stack))

    def test_fex_needs_its_arm64_halves(self):
        with self.assertRaisesRegex(ValueError,'arm64'):self.prepare(fex=True)
        self.add_fex()
        (self.bridge/'aarch64-unix/wineopenxr.so').unlink()
        with self.assertRaisesRegex(ValueError,'wineopenxr.so'):self.prepare(fex=True)
        self.assertFalse(self.output.exists())
        with self.assertRaisesRegex(ValueError,'build id'):self.prepare(fex=True,fex_build='not a build')

    def test_preview_rosetta_and_fex_tools_share_one_build(self):
        # Both tools of a CrossOver Preview build share one runner install, so the main tool
        # may be the Preview's Rosetta tool; each variant names the build once.
        self.add_fex()
        out=self.prepare(fex=True,fex_build=notproton.DEFAULT_BUILD)
        variants=(out/'notproton/variants/threshold-xr.conf').read_text()
        self.assertEqual(variants.count('build = '+notproton.DEFAULT_BUILD),2)

    def test_fex_lays_arm64_native_halves_beside_the_emulated_pe(self):
        self.add_fex()
        out=self.prepare(fex=True,variants_field=True)
        bridge=out/'variants/bridge'
        self.assertEqual((bridge/'aarch64-unix/libopenxr_loader.dylib').read_bytes(),b'arm64 loader')
        self.assertTrue((bridge/'aarch64-unix/wineopenxr.so').is_file())
        # NotProton registers only aarch64-windows DLLs in a FEX prefix; FEX emulates the x86_64 PE.
        self.assertEqual((bridge/'aarch64-windows/wineopenxr.dll').read_bytes(),(bridge/'x86_64-windows/wineopenxr.dll').read_bytes())
        self.assertTrue((out/'variants/dxmt/aarch64-unix/winemetal.so').is_file())
        for name in notproton.DXMT_DLLS:
            self.assertEqual((out/'variants/dxmt/aarch64-windows'/name).read_bytes(),self.builtin)
        variants=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())
        for name in (notproton.BRIDGE_VARIANT,notproton.DXMT_VARIANT):
            self.assertEqual(values(variants[name],'build'),[notproton.DEFAULT_BUILD,notproton.DEFAULT_FEX_BUILD])
        plugins=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())
        main=plugins[notproton.PLUGIN]
        self.assertEqual(values(main,'tools'),['notproton-26.3',*notproton.DEFAULT_FEX_TOOLS])
        env=dict(v.split('=',1) for v in values(main,'env'))
        self.assertEqual(env['MWXR_NATIVE_RUNTIME_JSON_ARM64'],str(self.root/'monado/macos-arm64/share/openxr/1/openxr_monado.json'))
        self.assertEqual(env['MWXR_NATIVE_RUNTIME_JSON'],str(Path(self.artifacts['monado/macos-x86_64'])/'share/openxr/1/openxr_monado.json'))
        self.assertEqual(values(plugins[notproton.PLUGIN+'_OPENVR'],'tools'),values(main,'tools'))
        inventory=json.loads((out/'threshold-notproton.json').read_text())
        self.assertEqual(inventory['fex']['crossover_build'],notproton.DEFAULT_FEX_BUILD)
        self.assertIsNone(json.loads((notproton.prepare(self.stack,self.bridge,self.loader,self.root/'plain')
                                      /'threshold-notproton.json').read_text())['fex'])

    def test_fex_takes_the_bridge_arm64_half_from_its_release_package(self):
        self.add_fex()
        (self.bridge/'aarch64-unix/wineopenxr.so').unlink()
        (self.bridge/'lib/aarch64/libopenxr_loader.dylib').unlink()
        package=self.root/'threshold-wine-xr/macos-arm64'
        self.write(package,'aarch64-unix/wineopenxr.so',b'released arm64 module')
        self.write(package,'lib/libopenxr_loader.dylib',b'released arm64 loader')
        stack=json.loads(self.stack.read_text())
        stack['artifacts']['threshold-wine-xr/macos-arm64']=str(package)
        self.stack.write_text(json.dumps(stack))
        out=self.prepare(fex=True)
        unix=out/'variants/bridge/aarch64-unix'
        self.assertEqual((unix/'libopenxr_loader.dylib').read_bytes(),b'released arm64 loader')
        self.assertTrue((unix/'wineopenxr.so').is_file())

    def test_fex_prefers_an_arm64ec_dxmt(self):
        self.add_fex(arm64ec=True)
        out=self.prepare(fex=True)
        for name in notproton.DXMT_DLLS:
            self.assertEqual((out/'variants/dxmt/aarch64-windows'/name).read_bytes(),self.builtin+b'arm64x')

    def test_fex_tools_skip_rows_without_arm64_pieces(self):
        self.write(Path(self.artifacts['dxmt/macos-x86_64']),'x86_64-unix/winemetal.so',b'..DXMT_STAY_WARPED..')
        self.add_fex()
        wine=self.root/'vulkan-wine'
        for name in notproton.VULKAN_WINE_FILES:
            self.write(wine,name,self.builtin if name.endswith('.dll') else b'fixture')
        kk=self.root/'kk'
        self.write(kk,'lib/libvulkan.1.dylib')
        self.write(kk,'icd/'+notproton.KK_ICD,json.dumps({'ICD':{'library_path':str(self.write(kk,'lib/libvulkan_kosmickrisp.dylib'))}}).encode())
        out=self.prepare(fex=True,vulkan_wine=wine,kosmickrisp=kk)
        variants=records((out/'notproton/variants'/notproton.CONF_NAME).read_text())
        self.assertEqual(values(variants[notproton.VULKAN_VARIANT],'build'),[notproton.DEFAULT_BUILD])
        plugins=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())
        self.assertEqual(values(plugins[notproton.PLUGIN+'_VULKAN'],'tools'),['notproton-26.3'])
        # The arm64 DXMT has no foveation, so foveation stays with the Rosetta tool.
        self.assertEqual(values(plugins[notproton.PLUGIN+'_FOVEATION'],'tools'),['notproton-26.3'])
        self.write(self.root/'dxmt/macos-arm64','aarch64-unix/winemetal.so',b'..DXMT_STAY_WARPED..')
        out=self.prepare_again(fex=True)
        plugins=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())
        self.assertEqual(values(plugins[notproton.PLUGIN+'_FOVEATION'],'tools'),['notproton-26.3',*notproton.DEFAULT_FEX_TOOLS])

    @unittest.skipUnless(sys.platform=='darwin','needs clang and otool')
    def test_dxmt_package_library_beside_winemetal_travels_with_it(self):
        # A package's winemetal.so finds libthreshold_foveation through @loader_path, so the
        # library sits beside it and no absolute rpath names it.
        unix=Path(self.artifacts['dxmt/macos-x86_64'])/'x86_64-unix'
        lib=unix/'libthreshold_foveation.1.dylib'
        subprocess.run(['clang','-arch','x86_64','-shared','-x','c','-','-o',str(lib),
                        '-Wl,-install_name,@rpath/libthreshold_foveation.1.dylib','-Wl,-current_version,0.2.1'],
                       input=b'int tf(void){return 1;}\n',check=True)
        subprocess.run(['clang','-arch','x86_64','-shared','-x','c','-','-x','none','-o',str(unix/'winemetal.so'),str(lib),
                        '-Wl,-rpath,@loader_path/'],input=b'extern int tf(void);int wm(void){return tf();}\n',check=True)
        out=self.prepare()
        self.assertTrue((out/'variants/dxmt/x86_64-unix/libthreshold_foveation.1.dylib').is_file())
        self.assertEqual(json.loads((out/'threshold-notproton.json').read_text())['dxmt_libraries'],
                         ['libthreshold_foveation.1.dylib'])

    def test_rejects_existing_output_missing_inputs_and_bad_ids(self):
        self.output.mkdir(parents=True)
        with self.assertRaises(ValueError):self.prepare()
        self.output.rmdir()
        with self.assertRaises(ValueError):self.prepare(build='26.3+other')
        with self.assertRaises(ValueError):self.prepare(tools=['notproton-*-fex'])
        (Path(self.artifacts['dxmt/windows-x86_64'])/'x86_64-windows/d3d11.dll').unlink()
        with self.assertRaises(ValueError):self.prepare()
        self.assertFalse(self.output.exists())
        self.assertEqual([p for p in self.output.parent.iterdir() if p.name.startswith('.notproton-')],[])

    def test_dll_without_builtin_mark_is_refused_before_publishing(self):
        self.write(Path(self.artifacts['dxmt/windows-x86_64']),'x86_64-windows/d3d11.dll',b'MZ'+b'\0'*78)
        with self.assertRaisesRegex(ValueError,'Wine builtin'):self.prepare()
        self.assertFalse(self.output.exists())

    def test_development_build_needs_a_named_loader(self):
        (self.bridge/'lib/libopenxr_loader.dylib').unlink()
        with self.assertRaisesRegex(ValueError,'libopenxr_loader'):self.prepare()
        loader=self.write(self.root,'loader/libopenxr_loader.dylib',b'loader')
        out=self.prepare(native_loader=loader)
        self.assertEqual((out/'variants/bridge/x86_64-unix/libopenxr_loader.dylib').read_bytes(),b'loader')

    def test_plugin_names_its_variants_only_when_asked(self):
        out=self.prepare()
        main=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN]
        self.assertEqual(values(main,'variants'),[])
        self.assertIn('Also pick',values(main,'description')[0])
        import shutil;shutil.rmtree(out)
        out=self.prepare(variants_field=True)
        main=records((out/'notproton/plugins'/notproton.CONF_NAME).read_text())[notproton.PLUGIN]
        self.assertEqual(values(main,'variants'),[notproton.BRIDGE_VARIANT,notproton.DXMT_VARIANT])
        self.assertNotIn('Also pick',values(main,'description')[0])

    def test_install_replaces_only_its_own_descriptors(self):
        out=self.prepare();support=self.root/'support'
        foreign=self.write(support,'plugins/'+notproton.CONF_NAME,b'[NOTPROTON_MINE]\nlabel = Mine\n')
        with self.assertRaises(ValueError):notproton.install(out,support)
        self.assertEqual(foreign.read_bytes(),b'[NOTPROTON_MINE]\nlabel = Mine\n')
        foreign.unlink()
        installed=notproton.install(out,support)
        self.assertEqual(len(installed),2)
        notproton.install(out,support)  # rerunning replaces what it wrote
        self.assertEqual((support/'variants'/notproton.CONF_NAME).read_text(),(out/'notproton/variants'/notproton.CONF_NAME).read_text())

    def test_descriptor_values_cannot_break_the_grammar(self):
        with self.assertRaises(ValueError):notproton.render([('NOTPROTON_X',[('label','a\tb')])])
        with self.assertRaises(ValueError):notproton.render([('NOTPROTON_X',[('label','')])])

    @unittest.skipUnless(os.environ.get('NOTPROTON_SOURCE'),'set NOTPROTON_SOURCE to a NotProton checkout')
    def test_notproton_reads_every_record_without_refusal(self):
        script=Path(os.environ['NOTPROTON_SOURCE'])/'dylib/feats/compat_run.sh'
        # A NotProton with plugin variants reads the field; set NOTPROTON_VARIANTS_FIELD=1 for one.
        self.add_win32()
        out=self.prepare(variants_field=os.environ.get('NOTPROTON_VARIANTS_FIELD')=='1')
        # NotProton's launch-side reader, taken from its script as its own confcheck does.
        shell=('fn=$(sed -n "/^np_conf_normalise() (/,/^)$/p" "$1"); eval "$fn"; '
               'np_conf_normalise "$2/plugins" plugins plugin; np_conf_normalise "$2/variants" variants variant')
        result=subprocess.run(['sh','-c',shell,'sh',str(script),str(out/'notproton')],capture_output=True,text=True,check=True)
        lines=(result.stdout+result.stderr).splitlines()
        self.assertEqual([l for l in lines if l.startswith('!')],[])
        self.assertIn(notproton.PLUGIN+'\tprelaunch\t'+str(out/'notproton/win32/register.sh'),lines)
        ids={l.split('\t')[0] for l in lines}
        self.assertTrue({notproton.PLUGIN,notproton.PLUGIN+'_OPENVR',notproton.BRIDGE_VARIANT,notproton.DXMT_VARIANT}<=ids)

if __name__=='__main__':
    unittest.main()
