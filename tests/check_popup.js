const assert = require("node:assert/strict");
const vm = require("node:vm");
let request, calls = 0, errors = 0;
const context = {
    Proxmox: {Utils: {API2Request: options => { request = options; }}},
    Ext: {Msg: {alert: () => errors++, show: () => assert.fail("popup shown")}},
    gettext: text => text,
};
const widget = vm.runInNewContext("({" + process.argv[2] + "})", context);
function begin() {
    request = undefined;
    widget.checked_command(() => calls++);
    assert.equal(request.url, "/nodes/localhost/subscription");
    assert.equal(request.method, "GET");
}
for (const status of ["active", "NotFound", "Expired"]) {
    const before = calls;
    begin();
    assert.equal(calls, before);
    request.success({result: {data: {status}}});
    assert.equal(calls, before + 1);
}
begin();
request.failure({htmlStatus: "Unavailable"});
assert.equal(errors, 1);
assert.equal(calls, 3);
