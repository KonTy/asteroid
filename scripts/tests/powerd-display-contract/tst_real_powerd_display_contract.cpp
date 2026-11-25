#include "powerdqnameddisplaytransport.h"

#include <QFile>
#include <QSet>
#include <QTest>
#include <QXmlStreamReader>

class TestPowerdDisplayAdapter : public QObject
{
    Q_OBJECT

private slots:
    void realPowerdDisplayXmlBindsExactContract();

private:
    static QStringList argumentTypes(
        const PowerdNamedDisplayTransport::MethodSpec &method,
        const QString &direction);
};

QStringList TestPowerdDisplayAdapter::argumentTypes(
    const PowerdNamedDisplayTransport::MethodSpec &method,
    const QString &direction)
{
    QStringList types;
    for (const auto &argument : method.arguments) {
        const bool isInput = argument.direction.isEmpty()
            || argument.direction == QStringLiteral("in");
        if ((direction == QStringLiteral("in") && isInput)
                || (direction == QStringLiteral("out")
                    && argument.direction == QStringLiteral("out"))) {
            types.append(argument.type);
        }
    }
    return types;
}

static bool hasSignal(const QString &xml, const QString &name,
                      const QString &signature)
{
    QXmlStreamReader reader(xml);
    QString currentInterface;
    QString currentSignal;
    QString currentSignature;
    while (!reader.atEnd()) {
        reader.readNext();
        if (reader.isStartElement()) {
            if (reader.name() == QLatin1String("interface")) {
                currentInterface = reader.attributes()
                    .value(QStringLiteral("name")).toString();
            } else if (reader.name() == QLatin1String("signal")) {
                currentSignal = reader.attributes()
                    .value(QStringLiteral("name")).toString();
                currentSignature.clear();
            } else if (reader.name() == QLatin1String("arg")
                       && currentSignal == name) {
                currentSignature += reader.attributes()
                    .value(QStringLiteral("type")).toString();
            }
        } else if (reader.isEndElement()
                   && reader.name() == QLatin1String("signal")) {
            if (currentInterface ==
                    QLatin1String("org.bolideos.powerd.ProfileManager")
                    && currentSignal == name
                    && currentSignature == signature) {
                return true;
            }
            currentSignal.clear();
        }
    }
    return false;
}

void TestPowerdDisplayAdapter::realPowerdDisplayXmlBindsExactContract()
{
    const QByteArray xmlPath = qgetenv("BOLIDE_POWERD_XML");
    QVERIFY2(!xmlPath.isEmpty(), "BOLIDE_POWERD_XML is required");
    QFile file(QString::fromUtf8(xmlPath));
    QVERIFY2(file.open(QIODevice::ReadOnly), qPrintable(file.errorString()));
    const QString xml = QString::fromUtf8(file.readAll());

    PowerdNamedDisplayTransport transport;
    transport.m_serviceOwned = true;
    transport.m_ownerGeneration = 1;
    transport.m_requireSignalConnection = false;
    QVERIFY2(transport.parseIntrospection(xml, 1),
             "real powerd XML did not bind the display contract");
    QVERIFY(transport.available());

    const auto interfaceName =
        QStringLiteral("org.bolideos.powerd.ProfileManager");
    QCOMPARE(transport.m_stateMethod.interface, interfaceName);
    QCOMPARE(transport.m_stateMethod.name,
             QStringLiteral("GetDisplayState"));
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_stateMethod, QStringLiteral("in")),
             QStringList());
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_stateMethod, QStringLiteral("out")),
             QStringList{QStringLiteral("s")});

    QCOMPARE(transport.m_policyMethod.name,
             QStringLiteral("SetDisplayPolicy"));
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_policyMethod, QStringLiteral("in")),
             QStringList{QStringLiteral("s")});
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_policyMethod, QStringLiteral("out")),
             QStringList{QStringLiteral("s")});

    QCOMPARE(transport.m_displayMethod.name,
             QStringLiteral("RequestDisplayState"));
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_displayMethod, QStringLiteral("in")),
             QStringList{QStringLiteral("b")});
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_displayMethod, QStringLiteral("out")),
             QStringList{QStringLiteral("s")});
    QCOMPARE(transport.m_acquireLeaseMethod.name,
             QStringLiteral("AcquireDisplayInputLease"));
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_acquireLeaseMethod, QStringLiteral("in")),
             QStringList({QStringLiteral("s"), QStringLiteral("i")}));
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_acquireLeaseMethod, QStringLiteral("out")),
             QStringList{QStringLiteral("s")});

    QCOMPARE(transport.m_renewLeaseMethod.name,
             QStringLiteral("RenewDisplayInputLease"));
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_renewLeaseMethod, QStringLiteral("in")),
             QStringList({QStringLiteral("s"), QStringLiteral("i")}));
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_renewLeaseMethod, QStringLiteral("out")),
             QStringList{QStringLiteral("s")});

    QCOMPARE(transport.m_releaseLeaseMethod.name,
             QStringLiteral("ReleaseDisplayInputLease"));
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_releaseLeaseMethod, QStringLiteral("in")),
             QStringList{QStringLiteral("s")});
    QCOMPARE(TestPowerdDisplayAdapter::argumentTypes(
                 transport.m_releaseLeaseMethod, QStringLiteral("out")),
             QStringList{QStringLiteral("s")});

    QVERIFY(hasSignal(xml, QStringLiteral("DisplayStateChanged"),
                      QStringLiteral("s")));
}

QTEST_MAIN(TestPowerdDisplayAdapter)
#include "tst_real_powerd_display_contract.moc"
