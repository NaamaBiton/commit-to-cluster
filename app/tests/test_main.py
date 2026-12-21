from fastapi.testclient import TestClient

from main import app

client = TestClient(app)


def test_home():
    r = client.get("/")
    assert r.status_code == 200
    assert r.json() == {"message": "DevSecOps Pipeline"}


def test_health():
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"status": "healthy"}


def test_unknown_route_returns_404():
    assert client.get("/does-not-exist").status_code == 404
