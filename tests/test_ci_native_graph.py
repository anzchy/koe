"""Generated-target + typed dump-package graph controls. All subprocesses mocked."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'tools/ci'))
from native_package_graph import native_requires_grdb, verify_native_lock
from verify_package_locks import PackageLockFailure, REVISION, LOCATION

class NativePackageGraphTests(unittest.TestCase):
    def fixture(self,root,store=False):
        for name in ('KoeKit','KoeProbe'):
            p=root/'apps/apple'/name;p.mkdir(parents=True);(p/'Package.swift').write_text('// synthetic, never executed')
        project=root/'private-project';project.mkdir()
        objects={'main':dict(isa='PBXProject',targets=['app'],packageReferences=['pkg']),
                 'app':dict(isa='PBXNativeTarget',name='KoeProbe',productType='com.apple.product-type.application',packageProductDependencies=['product']),
                 'product':dict(isa='XCSwiftPackageProductDependency',package='pkg',productName='KoeProbeCore'),
                 'pkg':dict(isa='XCLocalSwiftPackageReference',relativePath=str(root/'apps/apple/KoeProbe'))}
        def target(name,deps):return dict(name=name,type='regular',dependencies=deps)
        def product(name):return dict(name=name,targets=[name])
        kit=dict(products=[product('KoeDownload'),product('KoeStore')],targets=[target('KoeDownload',[]),target('KoeStore',[{'byName':['KoeDownload',None]},{'product':['GRDB','GRDB.swift',None,None]}])],dependencies=[{'sourceControl':[dict(identity='grdb.swift',location={'remote':[dict(urlString=LOCATION)]},requirement={'exact':['7.12.1']})]}])
        probe=dict(products=[product('KoeProbeCore')],targets=[target('KoeProbeCore',[{'product':[p,'KoeKit',None,None]} for p in (['KoeDownload','KoeStore'] if store else ['KoeDownload'])])],dependencies=[{'fileSystem':[dict(identity='koekit',path=str(root/'apps/apple/KoeKit'))]}])
        dumps={'KoeKit':kit,'KoeProbe':probe}
        def run(argv,**kwargs):
            if argv[:4]==['plutil','-convert','json','-o']:
                data=dict(rootObject='main',objects=objects)
            elif argv[:2]==['swift','package'] and argv[-1]=='dump-package':
                data=dumps[Path(argv[argv.index('--package-path')+1]).name]
            else:raise AssertionError('Unexpected native-tool API')
            return subprocess.CompletedProcess(argv,0,json.dumps(data),'')
        return project,objects,dumps,run
    def add_koe(self,root,objects,dumps,product='KoeStore'):
        path=root/'apps/apple/KoeApp';path.mkdir();(path/'Package.swift').write_text('// synthetic, never executed')
        objects['main']['targets'].append('koe');objects['main']['packageReferences'].append('koepkg')
        objects['koe']=dict(isa='PBXNativeTarget',name='Koe',productType='com.apple.product-type.application',packageProductDependencies=['koeproduct'])
        objects['koeproduct']=dict(isa='XCSwiftPackageProductDependency',productName='KoeAppUI')
        objects['koepkg']=dict(isa='XCLocalSwiftPackageReference',relativePath=str(path))
        dumps['KoeApp']=dict(products=[dict(name='KoeAppUI',targets=['KoeAppUI','KoeAppCore'])],
            targets=[dict(name='KoeAppUI',type='regular',dependencies=[{'byName':['KoeAppCore',None]}]),
                     dict(name='KoeAppCore',type='regular',dependencies=[{'product':[product,'KoeKit',None,None]}])],
            dependencies=[{'fileSystem':[dict(identity='koekit',path=str(root/'apps/apple/KoeKit'))]}])
    def test_koe_target_alone_can_require_the_pin(self):
        for product,required in (('KoeStore',True),('KoeDownload',False)):
            with self.subTest(product=product),tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp);project,objects,dumps,run=self.fixture(root);self.add_koe(root,objects,dumps,product)
                self.assertEqual(native_requires_grdb(root,project,run,project),required)
    def test_koe_target_faults_fail_closed_even_when_probe_already_requires_the_pin(self):
        for fault in ('absent','type','unlinked','product','root'):
            with self.subTest(fault=fault),tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp);project,objects,dumps,run=self.fixture(root,True);self.add_koe(root,objects,dumps)
                if fault=='absent':objects['main']['targets'].remove('koe')
                if fault=='type':objects['koe']['productType']='com.apple.product-type.tool'
                if fault=='unlinked':objects['koe']['packageProductDependencies']=[]
                if fault=='product':objects['koeproduct']['productName']='UnknownProduct'
                if fault=='root':dumps['KoeApp']['dependencies'][0]['fileSystem'][0]['path']=str(root.parent/'outside-private-sentinel')
                with self.assertRaisesRegex(PackageLockFailure,'^NATIVE_PACKAGE_GRAPH_UNVERIFIED$'):native_requires_grdb(root,project,run,project)
    def test_actual_consumed_graph_distinguishes_unrelated_store_and_consumed_store(self):
        for store in (False,True):
            with self.subTest(store=store),tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp);project,objects,dumps,run=self.fixture(root,store)
                self.assertEqual(native_requires_grdb(root,project,run,project),store)
    def test_xcodegen_local_product_without_package_ref_requires_unique_export(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);project,objects,dumps,run=self.fixture(root)
            del objects['product']['package']
            self.assertFalse(native_requires_grdb(root,project,run,project))
    def test_unknown_target_product_edge_root_remote_and_conditional_fail_closed(self):
        for fault in ('target','product','edge','root','remote','condition','cycle','duplicate','noexports'):
            with self.subTest(fault=fault),tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp);project,objects,dumps,run=self.fixture(root,True)
                if fault=='target':objects['app']['name']='DifferentApp'
                if fault=='product':objects['product']['productName']='UnknownProduct'
                if fault=='edge':dumps['KoeKit']['targets'][1]['dependencies'].append({'unknown':['x']})
                if fault=='root':dumps['KoeProbe']['dependencies'][0]['fileSystem'][0]['path']=str(root.parent/'outside-private-sentinel')
                if fault=='remote':dumps['KoeKit']['dependencies'][0]['sourceControl'][0]['requirement']={'range':['7','8']}
                if fault=='condition':dumps['KoeKit']['targets'][1]['dependencies'][0]['byName'][1]={'platformNames':['macos']}
                if fault=='cycle':dumps['KoeKit']['targets'][0]['dependencies']=[{'byName':['KoeDownload',None]}]
                if fault=='duplicate':objects['app']['packageProductDependencies'].append('product')
                if fault=='noexports':dumps['KoeProbe']={}
                with self.assertRaisesRegex(PackageLockFailure,'^NATIVE_PACKAGE_GRAPH_UNVERIFIED$'):native_requires_grdb(root,project,run,project)
    def test_actual_pin_required_only_for_consumption_and_optional_pin_never_ignored(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/'Package.resolved'
            self.assertTrue(verify_native_lock(p,False))
            with self.assertRaisesRegex(PackageLockFailure,'PACKAGE_LOCK_MISSING'):verify_native_lock(p,True)
            p.write_text(json.dumps(dict(version=3,pins=[])))
            self.assertTrue(verify_native_lock(p,False))
            with self.assertRaises(PackageLockFailure):verify_native_lock(p,True)
            pin=dict(identity='grdb.swift',kind='remoteSourceControl',location=LOCATION,state=dict(version='7.12.1',revision=REVISION))
            p.write_text(json.dumps(dict(version=3,pins=[pin])))
            self.assertTrue(verify_native_lock(p,True));self.assertTrue(verify_native_lock(p,False))
            pin['state']['version']='7.12.2';p.write_text(json.dumps(dict(version=3,pins=[pin])))
            for required in (False,True):
                with self.assertRaises(PackageLockFailure):verify_native_lock(p,required)
