import importlib.util
import json
from pathlib import Path
import sqlite3
import unittest

spec = importlib.util.spec_from_file_location("pipeline", Path(__file__).with_name("run-picture-pipeline.py"))
pipeline = importlib.util.module_from_spec(spec); spec.loader.exec_module(pipeline)


class PictureContextTests(unittest.TestCase):
    def test_old_catalog_without_optional_tables_has_no_context(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        self.assertEqual(pipeline.confirmed_contexts(db, {"v1"}), {})

    def test_only_current_human_reviews_and_regional_labels_are_passed(self):
        db = sqlite3.connect(":memory:"); self.addCleanup(db.close)
        db.executescript("""
          create table people_faces(id,version_id,bbox,active);
          create table people_reviews(face_id,person_id);
          create table people_entities(id,name,merged_into);
          create table catalog_place_bindings(version_id,cell_id);
          create table catalog_place_cache(cell_id,payload,status);
          insert into people_entities values('p1','已确认姓名',null);
          insert into people_faces values('f1','v1','[0.1,0.2,0.3,0.4]',1),('unknown','v1','[0,0,0.2,0.2]',1),
             ('old','v2','[0,0,0.2,0.2]',1),('inactive','v1','[0,0,0.2,0.2]',0);
          insert into people_reviews values('f1','p1'),('old','p1'),('inactive','p1');
          insert into catalog_place_bindings values('v1','cell');
        """)
        db.execute("insert into catalog_place_cache values(?,?,?)", ("cell", json.dumps({
            "country": "中国", "administrativeArea": "广东", "locality": "广东", "street": "不得带入",
            "precision": "regional_approximate_grid_0.02deg"}), "resolved"))
        context = pipeline.confirmed_contexts(db, {"v1"})
        self.assertEqual(list(context), ["v1"])
        self.assertEqual(len(context["v1"]["people"]), 1)
        self.assertEqual(context["v1"]["people"][0]["name"], "已确认姓名")
        self.assertEqual(context["v1"]["place"]["displayName"], "中国 · 广东")
        self.assertNotIn("不得带入", json.dumps(context, ensure_ascii=False))


    def test_ignored_and_automatic_faces_never_enter_human_context(self):
        db = sqlite3.connect(":memory:"); self.addCleanup(db.close)
        db.executescript("""
          create table people_faces(id,version_id,bbox,active);
          create table people_reviews(face_id,person_id);
          create table people_entities(id,name,merged_into);
          create table people_ignored(face_id,updated_at);
          create table people_matches(face_id,person_id);
          insert into people_entities values('p','家人',null);
          insert into people_faces values('ignored','v','[0,0,0.3,0.3]',1),('auto','v','[0.4,0.4,0.3,0.3]',1);
          insert into people_reviews values('ignored','p');
          insert into people_ignored values('ignored',1);
          insert into people_matches values('auto','p');
        """)
        self.assertEqual(pipeline.confirmed_contexts(db, {'v'}), {})
        db.execute("delete from people_ignored")
        self.assertEqual(len(pipeline.confirmed_contexts(db, {'v'})['v']['people']), 1)


if __name__ == "__main__": unittest.main()
